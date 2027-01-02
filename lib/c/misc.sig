//! musl's `misc` folder: what has no better place. The larger parts have files of their own.

const builtin = @import("builtin");
const arch = builtin.cpu.arch;

const std = @import("std");
const linux = std.os.linux;

const symbol = @import("../c.sig").symbol;

const files = @import("stat.sig");
const internal = @import("internal.sig");
const sys = @import("sys/call.sig");
const call = sys.call;

extern "c" fn __synccall(*const fn (*anyopaque) callconv(.c) void, *anyopaque) void;
extern "c" fn pthread_setcancelstate(c_int, ?*c_int) c_int;
extern "c" fn getenv([*:0]const u8) ?[*:0]u8;
extern "c" fn getcwd(?[*]u8, usize) ?[*:0]u8;
extern "c" fn strdup([*:0]const u8) ?[*:0]u8;
extern "c" fn fcntl(c_int, c_int, ...) c_int;
extern "c" fn open([*:0]const u8, c_int, ...) c_int;
extern "c" fn dprintf(c_int, [*:0]const u8, ...) c_int;
extern "c" fn getgrouplist([*:0]const u8, c_uint, [*]c_uint, *c_int) c_int;
extern "c" fn setgroups(usize, [*]const c_uint) c_int;

comptime {
    _ = @import("misc/getopt.sig");
    _ = @import("misc/ioctl.sig");
    _ = @import("misc/mntent.sig");
    _ = @import("misc/path.sig");
    _ = @import("misc/pty.sig");
    _ = @import("misc/syslog.sig");
    _ = @import("misc/wordexp.sig");

    if (builtin.target.isMuslLibC()) {
        symbol(&a64l, "a64l");
        symbol(&l64a, "l64a");
        symbol(&getsubopt, "getsubopt");
        symbol(&fmtmsg, "fmtmsg");

        symbol(&get_current_dir_name, "get_current_dir_name");
        symbol(&getdomainname, "getdomainname");
        symbol(&setdomainname, "setdomainname");
        symbol(&gethostid, "gethostid");
        symbol(&getentropy, "getentropy");
        symbol(&getauxval, "getauxval");
        symbol(&getauxval, "__getauxval");
        symbol(&issetugid, "issetugid");
        symbol(&initgroups, "initgroups");
        symbol(&lockf, "lockf");
        symbol(&syscall, "syscall");

        symbol(&getpriority, "getpriority");
        symbol(&setpriority, "setpriority");
        symbol(&getrlimit, "getrlimit");
        symbol(&setrlimit, "setrlimit");
        symbol(&getrusage, sys.timeName("getrusage", "__getrusage_time64"));
    }
}

// Texts.

const digits = "./0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";

/// Up to six digits of 6 bits, the lowest first. The result has the sign of its 32 bits.
fn a64l(s: [*:0]const u8) callconv(.c) c_long {
    var x: u64 = 0;
    for (s[0..6], 0..) |char, i| {
        if (char == 0) break;
        const digit = std.mem.findScalar(u8, digits, char) orelse break;
        x |= @as(u64, digit) << @intCast(6 * i);
    }
    return @as(i32, @bitCast(@as(u32, @truncate(x))));
}

var l64a_text: [7]u8 = undefined;

fn l64a(number: c_long) callconv(.c) [*:0]u8 {
    var x: u32 = @truncate(@as(c_ulong, @bitCast(number)));
    var n: usize = 0;
    while (x != 0) : (x >>= 6) {
        l64a_text[n] = digits[x & 63];
        n += 1;
    }
    l64a_text[n] = 0;
    return @ptrCast(&l64a_text);
}

fn getsubopt(opt: *[*:0]u8, keys: [*:null]const ?[*:0]const u8, val: *?[*:0]u8) callconv(.c) c_int {
    const s = opt.*;
    val.* = null;
    var end: usize = 0;
    while (s[end] != 0 and s[end] != ',') end += 1;
    if (s[end] == ',') {
        s[end] = 0;
        opt.* = s + end + 1;
    } else {
        opt.* = s + end;
    }

    const suboption = s[0..end];
    var i: usize = 0;
    while (keys[i]) |key| : (i += 1) {
        const name = std.mem.span(key);
        if (!std.mem.startsWith(u8, suboption, name)) continue;
        if (suboption.len != name.len) {
            if (suboption[name.len] != '=') continue;
            val.* = s + name.len + 1;
        }
        return @intCast(i);
    }
    return -1;
}

/// Public domain fmtmsg()
/// Written by Isaac Dunham, 2014
fn fmtmsg(
    classification: c_long,
    label: ?[*:0]const u8,
    severity: c_int,
    text: ?[*:0]const u8,
    action: ?[*:0]const u8,
    tag: ?[*:0]const u8,
) callconv(.c) c_int {
    const print = 256;
    const console = 512;
    const no_message = 1;
    const no_console = 4;

    var state: c_int = undefined;
    _ = pthread_setcancelstate(internal.PTHREAD_CANCEL_DISABLE, &state);
    defer _ = pthread_setcancelstate(state, null);

    const parts: Parts = .{ .label = label, .severity = severity, .text = text, .action = action, .tag = tag };
    var result: c_int = 0;
    if (classification & console != 0) {
        const fd = open("/dev/console", sys.O.WRONLY);
        if (fd < 0) {
            result = no_console;
        } else {
            if (!parts.write(fd, Parts.all)) result = no_console;
            _ = call(.close, .{fd});
        }
    }
    if (classification & print != 0) {
        const wanted = if (getenv("MSGVERB")) |verbs| Parts.chosen(std.mem.span(verbs)) else Parts.all;
        if (!parts.write(2, wanted)) result |= no_message;
    }
    return if (result == (no_console | no_message)) -1 else result;
}

const Parts = struct {
    label: ?[*:0]const u8,
    severity: c_int,
    text: ?[*:0]const u8,
    action: ?[*:0]const u8,
    tag: ?[*:0]const u8,

    const names = [_][]const u8{ "label", "severity", "text", "action", "tag" };
    const all = 0xff;

    /// The bits of the parts in the variable MSGVERB. One that nobody knows makes it invalid.
    fn chosen(verbs: []const u8) u8 {
        var bits: u8 = 0;
        var rest = verbs;
        while (rest.len != 0) {
            const end = std.mem.findScalar(u8, rest, ':') orelse rest.len;
            bits |= for (names, 0..) |name, i| {
                if (std.mem.eql(u8, rest[0..end], name)) break @as(u8, 1) << @intCast(i);
            } else return all;
            rest = if (end == rest.len) "" else rest[end + 1 ..];
        }
        return if (bits == 0) all else bits;
    }

    fn write(parts: Parts, fd: c_int, wanted: u8) bool {
        const severity_text: [*:0]const u8 = switch (parts.severity) {
            1 => "HALT: ",
            2 => "ERROR: ",
            3 => "WARNING: ",
            4 => "INFO: ",
            // musl's dprintf gets a null pointer here.
            else => "(null)",
        };
        const label = if (wanted & 1 != 0) parts.label else null;
        const severity = if (wanted & 2 != 0 and parts.severity != 0) severity_text else "";
        const text = if (wanted & 4 != 0) parts.text else null;
        const action = if (wanted & 8 != 0) parts.action else null;
        const tag = if (wanted & 16 != 0) parts.tag else null;
        return dprintf(
            fd,
            "%s%s%s%s%s%s%s%s\n",
            orEmpty(label),
            when(label, ": "),
            severity,
            orEmpty(text),
            when(action, "\nTO FIX: "),
            orEmpty(action),
            when(action, " "),
            orEmpty(tag),
        ) >= 1;
    }

    fn orEmpty(s: ?[*:0]const u8) [*:0]const u8 {
        return s orelse "";
    }

    fn when(s: ?[*:0]const u8, then: [*:0]const u8) [*:0]const u8 {
        return if (s != null) then else "";
    }
};

// The process and the system.

/// The name that the shell has for the directory, if it is right.
fn get_current_dir_name() callconv(.c) ?[*:0]u8 {
    if (getenv("PWD")) |name| {
        var by_name: files.Stat = undefined;
        var here: files.Stat = undefined;
        if (name[0] != 0 and files.stat(name, &by_name) == 0 and files.stat(".", &here) == 0 and
            by_name.dev == here.dev and by_name.ino == here.ino) return strdup(name);
    }
    return getcwd(null, 0);
}

fn getdomainname(name: [*]u8, size: usize) callconv(.c) c_int {
    var uts: sys.Utsname = undefined;
    _ = call(.uname, .{&uts});
    const domain = std.mem.sliceTo(&uts.domainname, 0);
    if (domain.len >= size) return sys.fail(.INVAL);
    @memcpy(name[0..domain.len], domain);
    name[domain.len] = 0;
    return 0;
}

fn setdomainname(name: [*]const u8, len: usize) callconv(.c) c_int {
    return sys.int(call(.setdomainname, .{ name, len }));
}

fn gethostid() callconv(.c) c_long {
    return 0;
}

/// Not a cancellation point, unlike `getrandom`.
fn getentropy(buf: [*]u8, len: usize) callconv(.c) c_int {
    if (len > 256) return sys.fail(.IO);
    var done: usize = 0;
    while (done < len) {
        const r = call(.getrandom, .{ buf + done, len - done, 0 });
        if (r == sys.neg(.INTR)) continue;
        if (r < 0) return sys.int(r);
        done += @intCast(r);
    }
    return 0;
}

fn getauxval(item: c_ulong) callconv(.c) c_ulong {
    const AT_SECURE = 23;
    if (item == AT_SECURE) return internal.__libc.secure;
    const auxv = internal.__libc.auxv;
    var i: usize = 0;
    while (auxv[i] != 0) : (i += 2) if (auxv[i] == item) return auxv[i + 1];
    sys.setErrno(.NOENT);
    return 0;
}

fn issetugid() callconv(.c) c_int {
    return internal.__libc.secure;
}

fn initgroups(user: [*:0]const u8, gid: c_uint) callconv(.c) c_int {
    var groups: [32]c_uint = undefined;
    var count: c_int = groups.len;
    if (getgrouplist(user, gid, &groups, &count) < 0) return -1;
    return setgroups(@intCast(count), &groups);
}

fn lockf(fd: c_int, op: c_int, size: i64) callconv(.c) c_int {
    const Flock = extern struct { type: c_short, whence: c_short, start: c_longlong, len: c_longlong, pid: c_int };
    const F = sys.F;
    const from_here = 1;
    var lock: Flock = .{ .type = F.WRLCK, .whence = from_here, .start = 0, .len = size, .pid = 0 };
    switch (op) {
        0 => { // F_ULOCK
            lock.type = F.UNLCK;
            return fcntl(fd, F.SETLK, &lock);
        },
        1 => return fcntl(fd, F.SETLKW, &lock), // F_LOCK
        2 => return fcntl(fd, F.SETLK, &lock), // F_TLOCK
        3 => { // F_TEST
            lock.type = F.RDLCK;
            if (fcntl(fd, F.GETLK, &lock) < 0) return -1;
            if (lock.type == F.UNLCK or lock.pid == linux.getpid()) return 0;
            return sys.fail(.ACCES);
        },
        else => return sys.fail(.INVAL),
    }
}

fn syscall(number: c_long, ...) callconv(.c) c_long {
    var ap = @cVaStart();
    var a: [6]sys.Arg = undefined;
    for (&a) |*to| to.* = @cVaArg(&ap, sys.Arg);
    @cVaEnd(&ap);

    // Programs may ask for system calls that are newer than the enumeration, so that none of its
    // checks may run.
    const word: usize = @bitCast(@as(isize, number));
    const nr = @as(*const linux.SYS, @ptrCast(&word)).*;
    if (arch == .s390x) {
        // Its arguments are in memory.
        if (word == @backingInt(linux.SYS.mmap)) return sys.ret(@bitCast(linux.syscall1(nr, @intFromPtr(&a))));
    }
    return sys.ret(@bitCast(linux.syscall6(nr, a[0], a[1], a[2], a[3], a[4], a[5])));
}

// Priorities, limits and what was used.

fn getpriority(which: c_int, who: c_uint) callconv(.c) c_int {
    const r = sys.int(call(.getpriority, .{ which, who }));
    return if (r < 0) r else 20 - r;
}

fn setpriority(which: c_int, who: c_uint, priority: c_int) callconv(.c) c_int {
    return sys.int(call(.setpriority, .{ which, who, priority }));
}

pub fn getrlimit(resource: c_int, limit: *sys.Rlimit) callconv(.c) c_int {
    const r = call(.prlimit64, .{ 0, resource, null, limit });
    if (comptime sys.has("getrlimit")) {
        // Before Linux 2.6.36.
        if (r == sys.neg(.NOSYS)) {
            var k: [2]c_ulong = undefined;
            if (sys.int(call(.getrlimit, .{ resource, &k })) < 0) return -1;
            const infinite = std.math.maxInt(c_ulong);
            limit.cur = if (k[0] == infinite) sys.Rlimit.infinity else k[0];
            limit.max = if (k[1] == infinite) sys.Rlimit.infinity else k[1];
            limit.fix();
            return 0;
        }
    }
    if (r == 0) limit.fix();
    return sys.int(r);
}

/// What older systems know for each thread, set for all.
const SetLimit = struct {
    limit: [2]c_ulong,
    resource: c_int,
    err: isize = -1,

    fn ofThread(p: *anyopaque) callconv(.c) void {
        const s: *SetLimit = @ptrCast(@alignCast(p));
        if (s.err <= 0) s.err = -call(.setrlimit, .{ s.resource, &s.limit });
    }
};

pub fn setrlimit(resource: c_int, given: *const sys.Rlimit) callconv(.c) c_int {
    var limit = given.*;
    limit.fix();
    const r = call(.prlimit64, .{ 0, resource, &limit, null });
    if (comptime !sys.has("setrlimit")) return sys.int(r);
    if (r != sys.neg(.NOSYS)) return sys.int(r);

    const most = @min(std.math.maxInt(c_ulong), sys.Rlimit.system_infinity);
    var s: SetLimit = .{
        .limit = .{ @intCast(@min(limit.cur, most)), @intCast(@min(limit.max, most)) },
        .resource = resource,
    };
    __synccall(&SetLimit.ofThread, &s);
    if (s.err > 0) std.c._errno().* = @intCast(s.err);
    return if (s.err != 0) -1 else 0;
}

fn getrusage(who: c_int, usage: *sys.Rusage) callconv(.c) c_int {
    if (sys.is_x32) {
        var k: [18]c_longlong = undefined;
        const r = call(.getrusage, .{ who, &k });
        if (r == 0) usage.fromWide(&k);
        return sys.int(r);
    }
    const r = call(.getrusage, .{ who, usage.place() });
    if (r == 0) usage.widen();
    return sys.int(r);
}

test a64l {
    try std.testing.expectEqual(0, a64l(""));
    try std.testing.expectEqual(2, a64l("0"));
    try std.testing.expectEqual(63 | (2 << 6), a64l("z0"));
    try std.testing.expectEqual(-1, a64l("zzzzz1"));
    try std.testing.expectEqualStrings("", std.mem.span(l64a(0)));
    try std.testing.expectEqualStrings("z0", std.mem.span(l64a(63 | (2 << 6))));
    try std.testing.expectEqual(0x12345678, a64l(l64a(0x12345678)));
}

test getsubopt {
    var buf = "ro,size=12,x".*;
    var opt: [*:0]u8 = &buf;
    const keys = [_:null]?[*:0]const u8{ "siz", "size", "ro" };
    var val: ?[*:0]u8 = undefined;
    try std.testing.expectEqual(2, getsubopt(&opt, &keys, &val));
    try std.testing.expectEqual(null, val);
    try std.testing.expectEqual(1, getsubopt(&opt, &keys, &val));
    try std.testing.expectEqualStrings("12", std.mem.span(val.?));
    try std.testing.expectEqual(-1, getsubopt(&opt, &keys, &val));
    try std.testing.expectEqual(0, opt[0]);
}

test "the parts of a message" {
    try std.testing.expectEqual(0b10101, Parts.chosen("text:tag:label"));
    try std.testing.expectEqual(0xff, Parts.chosen("text:tags"));
    try std.testing.expectEqual(0xff, Parts.chosen(""));
}
