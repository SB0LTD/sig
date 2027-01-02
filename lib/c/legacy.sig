//! musl's `legacy` folder: functions that programs should no longer use.

const builtin = @import("builtin");
const std = @import("std");

const symbol = @import("../c.sig").symbol;

const files = @import("stat.sig");
const internal = @import("internal.sig");
const limits = @import("misc.sig");
const sys = @import("sys/call.sig");
const Termios = @import("termios.sig").Termios;
const nftw = @import("misc/path.sig").nftw;
const faccessat = @import("unistd.sig").faccessat;

const File = opaque {};
extern "c" const stderr: *File;
extern "c" const __progname: ?[*:0]const u8;
extern "c" fn fprintf(*File, [*:0]const u8, ...) c_int;
extern "c" fn vfprintf(*File, [*:0]const u8, sys.VaArg) c_int;
extern "c" fn fputs([*:0]const u8, *File) c_int;
extern "c" fn putc(c_int, *File) c_int;
extern "c" fn perror(?[*:0]const u8) void;
extern "c" fn fopen([*:0]const u8, [*:0]const u8) ?*File;
extern "c" fn fmemopen(?*anyopaque, usize, [*:0]const u8) ?*File;
extern "c" fn fclose(*File) c_int;
extern "c" fn getline(*?[*:0]u8, *usize, *File) isize;
extern "c" fn dprintf(c_int, [*:0]const u8, ...) c_int;
extern "c" fn open([*:0]const u8, c_int, ...) c_int;
extern "c" fn read(c_int, [*]u8, usize) isize;
extern "c" fn close(c_int) c_int;
extern "c" fn dup2(c_int, c_int) c_int;
extern "c" fn chdir([*:0]const u8) c_int;
extern "c" fn setsid() c_int;
extern "c" fn fork() c_int;
extern "c" fn exit(c_int) noreturn;
extern "c" fn _exit(c_int) noreturn;
extern "c" fn geteuid() c_uint;
extern "c" fn getpwuid_r(c_uint, *Passwd, [*]u8, usize, *?*Passwd) c_int;
extern "c" fn tcgetattr(c_int, *Termios) c_int;
extern "c" fn tcsetattr(c_int, c_int, *const Termios) c_int;
extern "c" fn tcdrain(c_int) c_int;
extern "c" fn sysinfo(*sys.Sysinfo) c_int;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&cuserid, "cuserid");
        symbol(&daemon, "daemon");
        symbol(&euidaccess, "euidaccess");
        symbol(&euidaccess, "eaccess");
        symbol(&ftw, "ftw");
        symbol(&futimes, sys.timeName("futimes", "__futimes_time64"));
        symbol(&lutimes, sys.timeName("lutimes", "__lutimes_time64"));
        symbol(&getdtablesize, "getdtablesize");
        symbol(&getloadavg, "getloadavg");
        symbol(&getpagesize, "getpagesize");
        symbol(&getpass, "getpass");
        symbol(&ulimit, "ulimit");

        symbol(&warn, "warn");
        symbol(&vwarn, "vwarn");
        symbol(&warnx, "warnx");
        symbol(&vwarnx, "vwarnx");
        symbol(&err, "err");
        symbol(&verr, "verr");
        symbol(&errx, "errx");
        symbol(&verrx, "verrx");

        symbol(&setusershell, "setusershell");
        symbol(&getusershell, "getusershell");
        symbol(&endusershell, "endusershell");

        for ([_][]const u8{ "endutxent", "endutent", "setutxent", "setutent" }) |name| symbol(&nothing, name);
        for ([_][]const u8{ "getutxent", "getutent" }) |name| symbol(&noEntry, name);
        for ([_][]const u8{ "getutxid", "getutid", "getutxline", "getutline", "pututxline", "pututline" }) |name| {
            symbol(&noEntryLike, name);
        }
        for ([_][]const u8{ "updwtmpx", "updwtmp" }) |name| symbol(&dropEntry, name);
        for ([_][]const u8{ "utmpxname", "utmpname" }) |name| symbol(&utmpname, name);
    }
}

// Users.

const Passwd = extern struct {
    name: ?[*:0]u8,
    passwd: ?[*:0]u8,
    uid: c_uint,
    gid: c_uint,
    gecos: ?[*:0]u8,
    dir: ?[*:0]u8,
    shell: ?[*:0]u8,
};

const user_size = 20;
var user_name: [user_size]u8 = undefined;

fn cuserid(buf: ?*[user_size]u8) callconv(.c) ?*[user_size]u8 {
    if (buf) |to| to[0] = 0;
    var entry: Passwd = undefined;
    var found: ?*Passwd = null;
    var texts: [256 * @sizeOf(c_long)]u8 align(@alignOf(c_long)) = undefined;
    _ = getpwuid_r(geteuid(), &entry, &texts, texts.len, &found);
    const name = std.mem.span((found orelse return buf).name.?);
    if (name.len >= user_size) return buf;
    const to = buf orelse &user_name;
    @memcpy(to[0..name.len], name);
    to[name.len] = 0;
    return to;
}

fn euidaccess(path: [*:0]const u8, mode: c_int) callconv(.c) c_int {
    return faccessat(sys.AT.FDCWD, path, mode, sys.AT.EACCESS);
}

var password: [128]u8 = undefined;

fn getpass(prompt: [*:0]const u8) callconv(.c) ?[*:0]u8 {
    const INLCR = 0o100;
    const IGNCR = 0o200;
    const ICRNL = 0o400;
    const powerpc = builtin.cpu.arch.isPowerpc();
    const ECHO = 0o10;
    const ISIG = if (powerpc) 0x80 else 0o1;
    const ICANON = if (powerpc) 0x100 else 0o2;
    const TCSAFLUSH = 2;

    const fd = open("/dev/tty", sys.O.RDWR | sys.O.NOCTTY | sys.O.CLOEXEC);
    if (fd < 0) return null;
    var before: Termios = undefined;
    _ = tcgetattr(fd, &before);
    var quiet = before;
    quiet.lflag &= ~@as(c_uint, ECHO | ISIG);
    quiet.lflag |= ICANON;
    quiet.iflag &= ~@as(c_uint, INLCR | IGNCR);
    quiet.iflag |= ICRNL;
    _ = tcsetattr(fd, TCSAFLUSH, &quiet);
    _ = tcdrain(fd);

    _ = dprintf(fd, "%s", prompt);
    const r = read(fd, &password, password.len);
    if (r >= 0) {
        var len: usize = @intCast(r);
        if ((len > 0 and password[len - 1] == '\n') or len == password.len) len -= 1;
        password[len] = 0;
    }

    _ = tcsetattr(fd, TCSAFLUSH, &before);
    _ = dprintf(fd, "\n");
    _ = close(fd);
    return if (r < 0) null else @ptrCast(&password);
}

var shells: ?*File = null;
var shell_line: ?[*:0]u8 = null;
var shell_size: usize = 0;
const default_shells = "/bin/sh\n/bin/csh\n";

fn endusershell() callconv(.c) void {
    if (shells) |file| _ = fclose(file);
    shells = null;
}

fn setusershell() callconv(.c) void {
    if (shells == null) shells = fopen("/etc/shells", "rbe");
    // Only read.
    if (shells == null) shells = fmemopen(@constCast(default_shells.ptr), default_shells.len, "rb");
}

fn getusershell() callconv(.c) ?[*:0]u8 {
    if (shells == null) setusershell();
    const len = getline(&shell_line, &shell_size, shells orelse return null);
    if (len <= 0) return null;
    const line = shell_line.?;
    const last: usize = @intCast(len - 1);
    if (line[last] == '\n') line[last] = 0;
    return line;
}

// musl keeps no record of who is logged in.

const Utmpx = opaque {};

fn nothing() callconv(.c) void {}

fn noEntry() callconv(.c) ?*Utmpx {
    return null;
}

fn noEntryLike(_: ?*const Utmpx) callconv(.c) ?*Utmpx {
    return null;
}

fn dropEntry(_: ?[*:0]const u8, _: ?*const Utmpx) callconv(.c) void {}

fn utmpname(_: ?[*:0]const u8) callconv(.c) c_int {
    return sys.fail(.OPNOTSUPP);
}

// Processes and the system.

/// Like the shell's `&` and more: no terminal, and no way to get one again.
fn daemon(keep_directory: c_int, keep_files: c_int) callconv(.c) c_int {
    if (keep_directory == 0 and chdir("/") != 0) return -1;
    if (keep_files == 0) {
        const fd = open("/dev/null", sys.O.RDWR);
        if (fd < 0) return -1;
        const failed = dup2(fd, 0) < 0 or dup2(fd, 1) < 0 or dup2(fd, 2) < 0;
        if (fd > 2) _ = close(fd);
        if (failed) return -1;
    }
    if (!continueInChild()) return -1;
    if (setsid() < 0) return -1;
    if (!continueInChild()) return -1;
    return 0;
}

fn continueInChild() bool {
    const pid = fork();
    if (pid > 0) _exit(0);
    return pid == 0;
}

fn getdtablesize() callconv(.c) c_int {
    var limit: sys.Rlimit = undefined;
    _ = limits.getrlimit(sys.RLIMIT.NOFILE, &limit);
    return @intCast(@min(limit.cur, std.math.maxInt(c_int)));
}

fn ulimit(command: c_int, ...) callconv(.c) c_long {
    const UL_SETFSIZE = 2;
    var limit: sys.Rlimit = undefined;
    _ = limits.getrlimit(sys.RLIMIT.FSIZE, &limit);
    if (command == UL_SETFSIZE) {
        var ap = @cVaStart();
        const blocks = @cVaArg(&ap, c_long);
        @cVaEnd(&ap);
        limit.cur = 512 *% @as(c_ulonglong, @bitCast(@as(c_longlong, blocks)));
        if (limits.setrlimit(sys.RLIMIT.FSIZE, &limit) != 0) return -1;
    }
    return @bitCast(@as(c_ulong, @truncate(limit.cur / 512)));
}

fn getloadavg(to: [*]f64, count: c_int) callconv(.c) c_int {
    if (count <= 0) return if (count != 0) -1 else 0;
    var info: sys.Sysinfo = undefined;
    _ = sysinfo(&info);
    const n = @min(count, 3);
    for (to[0..@intCast(n)], info.loads[0..@intCast(n)]) |*average, load| {
        average.* = @as(f64, @floatFromInt(load)) / (1 << 16);
    }
    return n;
}

fn getpagesize() callconv(.c) c_int {
    return @intCast(internal.__libc.page_size);
}

// Files.

const Visit = *const fn ([*:0]const u8, *const files.Stat, c_int) callconv(.c) c_int;

/// `nftw` gives the function one argument more than it takes, which no processor's convention
/// minds.
fn ftw(path: [*:0]const u8, visit: Visit, fd_limit: c_int) callconv(.c) c_int {
    const FTW_PHYS = 1;
    return nftw(path, @ptrCast(visit), fd_limit, FTW_PHYS);
}

fn toTimespecs(times: *const [2]sys.Timeval) [2]sys.Timespec {
    var result: [2]sys.Timespec = undefined;
    for (&result, times) |*to, from| {
        // Like C, which has a `long` there. What is no number of nanoseconds, the system refuses.
        to.* = .{ .sec = from.sec, .nsec = @truncate(from.usec *% 1000) };
    }
    return result;
}

fn futimes(fd: c_int, times: ?*const [2]sys.Timeval) callconv(.c) c_int {
    const given = times orelse return files.futimens(fd, null);
    return files.futimens(fd, &toTimespecs(given));
}

fn lutimes(path: [*:0]const u8, times: ?*const [2]sys.Timeval) callconv(.c) c_int {
    const flags = sys.AT.SYMLINK_NOFOLLOW;
    const given = times orelse return files.utimensat(sys.AT.FDCWD, path, null, flags);
    return files.utimensat(sys.AT.FDCWD, path, &toTimespecs(given), flags);
}

// Complaints.

fn vwarn(format: ?[*:0]const u8, ap: sys.VaArg) callconv(.c) void {
    _ = fprintf(stderr, "%s: ", __progname);
    if (format) |f| {
        _ = vfprintf(stderr, f, ap);
        _ = fputs(": ", stderr);
    }
    perror(null);
}

fn vwarnx(format: ?[*:0]const u8, ap: sys.VaArg) callconv(.c) void {
    _ = fprintf(stderr, "%s: ", __progname);
    if (format) |f| _ = vfprintf(stderr, f, ap);
    _ = putc('\n', stderr);
}

fn verr(status: c_int, format: ?[*:0]const u8, ap: sys.VaArg) callconv(.c) noreturn {
    vwarn(format, ap);
    exit(status);
}

fn verrx(status: c_int, format: ?[*:0]const u8, ap: sys.VaArg) callconv(.c) noreturn {
    vwarnx(format, ap);
    exit(status);
}

fn warn(format: ?[*:0]const u8, ...) callconv(.c) void {
    var ap = @cVaStart();
    vwarn(format, sys.vaArg(&ap));
    @cVaEnd(&ap);
}

fn warnx(format: ?[*:0]const u8, ...) callconv(.c) void {
    var ap = @cVaStart();
    vwarnx(format, sys.vaArg(&ap));
    @cVaEnd(&ap);
}

fn err(status: c_int, format: ?[*:0]const u8, ...) callconv(.c) noreturn {
    var ap = @cVaStart();
    verr(status, format, sys.vaArg(&ap));
}

fn errx(status: c_int, format: ?[*:0]const u8, ...) callconv(.c) noreturn {
    var ap = @cVaStart();
    verrx(status, format, sys.vaArg(&ap));
}

test toTimespecs {
    const times = toTimespecs(&.{ .{ .sec = -1, .usec = 999_999 }, .{ .sec = 1 << 40, .usec = 1 } });
    try std.testing.expectEqual(-1, times[0].sec);
    try std.testing.expectEqual(999_999_000, times[0].nsec);
    try std.testing.expectEqual(1 << 40, times[1].sec);
}
