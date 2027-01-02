//! Messages for the log of the system.

const builtin = @import("builtin");
const std = @import("std");

const symbol = @import("../../c.sig").symbol;

const sys = @import("../sys/call.sig");
const call = sys.call;

extern "c" fn __lock(*c_int) void;
extern "c" fn __unlock(*c_int) void;
extern "c" fn pthread_setcancelstate(c_int, ?*c_int) c_int;
extern "c" fn socket(c_int, c_int, c_int) c_int;
extern "c" fn connect(c_int, *const anyopaque, c_uint) c_int;
extern "c" fn send(c_int, [*]const u8, usize, c_int) isize;
extern "c" fn getpid() c_int;
extern "c" fn vsnprintf([*]u8, usize, [*:0]const u8, sys.VaArg) c_int;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&openlog, "openlog");
        symbol(&closelog, "closelog");
        symbol(&setlogmask, "setlogmask");
        symbol(&syslog, "syslog");
        symbol(&vsyslog, "vsyslog");
        symbol(&__syslog_lockptr, "__syslog_lockptr");
    }
}

const LOG_PID = 0x01;
const LOG_CONS = 0x02;
const LOG_NDELAY = 0x08;
const LOG_PERROR = 0x20;
const LOG_USER = 1 << 3;
const LOG_FACMASK = 0x3f8;

var lock: [1]c_int = .{0};
/// `fork` takes the lock, too.
const __syslog_lockptr: *c_int = &lock[0];

/// What `openlog` and `setlogmask` say, and the connection. Behind the lock.
var ident: [32]u8 = @splat(0);
var options: c_int = 0;
var facility: c_int = LOG_USER;
var mask: c_int = 0xff;
var log_fd: c_int = -1;

fn enter() c_int {
    const disable = 1;
    var state: c_int = undefined;
    _ = pthread_setcancelstate(disable, &state);
    __lock(&lock[0]);
    return state;
}

fn leave(state: c_int) void {
    __unlock(&lock[0]);
    _ = pthread_setcancelstate(state, null);
}

fn setlogmask(new: c_int) callconv(.c) c_int {
    __lock(&lock[0]);
    defer __unlock(&lock[0]);
    const old = mask;
    if (new != 0) mask = new;
    return old;
}

const address: extern struct { family: c_ushort, path: [9:0]u8 } = .{ .family = 1, .path = "/dev/log\x00".* };

fn connectLog() bool {
    return connect(log_fd, &address, @sizeOf(@TypeOf(address))) >= 0;
}

fn openConnection() void {
    const AF_UNIX = 1;
    const SOCK_DGRAM = if (builtin.cpu.arch.isMips()) 1 else 2;
    log_fd = socket(AF_UNIX, SOCK_DGRAM | sys.O.CLOEXEC, 0);
    if (log_fd >= 0) _ = connectLog();
}

fn openlog(name: ?[*:0]const u8, new_options: c_int, new_facility: c_int) callconv(.c) void {
    const state = enter();
    defer leave(state);
    var n: usize = 0;
    if (name) |s| while (s[n] != 0 and n < ident.len - 1) : (n += 1) {
        ident[n] = s[n];
    };
    ident[n] = 0;
    options = new_options;
    facility = new_facility;
    if (options & LOG_NDELAY != 0 and log_fd < 0) openConnection();
}

fn closelog() callconv(.c) void {
    const state = enter();
    defer leave(state);
    _ = call(.close, .{log_fd});
    log_fd = -1;
}

const Header = struct {
    buf: []u8,
    len: usize = 0,

    fn text(h: *Header, s: []const u8) void {
        @memcpy(h.buf[h.len..][0..s.len], s);
        h.len += s.len;
    }
    /// At least `width` characters, with `fill` in front.
    fn number(h: *Header, x: u32, width: usize, fill: u8) void {
        var digits: [10]u8 = @splat(fill);
        var at = digits.len;
        var left = x;
        while (at == digits.len or left != 0) : (left /= 10) {
            at -= 1;
            digits[at] = @intCast('0' + left % 10);
        }
        h.text(digits[@min(at, digits.len - width)..]);
    }
    /// Like "Nov  5 09:08:07", in UTC.
    fn time(h: *Header, seconds: u64) void {
        const moment: std.time.epoch.EpochSeconds = .{ .secs = seconds };
        const day = moment.getEpochDay().calculateYearDay().calculateMonthDay();
        const month: usize = day.month.numeric();
        h.text("JanFebMarAprMayJunJulAugSepOctNovDec"[3 * (month - 1) ..][0..3]);
        h.text(" ");
        h.number(@as(u32, day.day_index) + 1, 2, ' ');
        const clock = moment.getDaySeconds();
        for ([_]u32{ clock.getHoursIntoDay(), clock.getMinutesIntoHour(), clock.getSecondsIntoMinute() }, " ::") |x, before| {
            h.text(&.{before});
            h.number(x, 2, '0');
        }
    }
};

/// The start of a message. The second result is where the part begins that people read.
fn writeHeader(buf: []u8, priority: c_int, seconds: u64, name: []const u8, pid: c_int) struct { usize, usize } {
    var h: Header = .{ .buf = buf };
    h.text("<");
    h.number(@intCast(priority), 1, ' ');
    h.text(">");
    h.time(seconds);
    h.text(" ");
    const readable = h.len;
    h.text(name);
    if (pid != 0) {
        h.text("[");
        h.number(@intCast(pid), 1, ' ');
        h.text("]");
    }
    h.text(": ");
    return .{ h.len, readable };
}

fn writeMessage(given: c_int, format: [*:0]const u8, ap: sys.VaArg) void {
    const errno = std.c._errno();
    const before = errno.*;
    if (log_fd < 0) openConnection();

    const priority = if (given & LOG_FACMASK == 0) given | facility else given;
    var now: sys.Timespec = undefined;
    _ = sys.clock_gettime(0, &now);
    const pid = if (options & LOG_PID != 0) getpid() else 0;
    var buf: [1024]u8 = undefined;
    const name = std.mem.sliceTo(&ident, 0);
    const start, const readable = writeHeader(&buf, priority, @intCast(@max(now.sec, 0)), name, pid);

    // The format may have %m.
    errno.* = before;
    const wanted = vsnprintf(buf[start..].ptr, buf.len - start, format, ap);
    if (wanted < 0) return;
    var len = @min(start + @as(usize, @intCast(wanted)), buf.len - 1);
    if (buf[len - 1] != '\n') {
        buf[len] = '\n';
        len += 1;
    }

    const sent = send(log_fd, &buf, len, 0) >= 0 or
        (lostConnection() and connectLog() and send(log_fd, &buf, len, 0) >= 0);
    const for_people = buf[readable..len];
    if (!sent and options & LOG_CONS != 0) {
        const flags = sys.O.WRONLY | sys.O.NOCTTY | sys.O.CLOEXEC | sys.O.LARGEFILE;
        const console = call(.openat, .{ sys.AT.FDCWD, "/dev/console", flags, 0 });
        if (console >= 0) {
            _ = call(.write, .{ console, for_people.ptr, for_people.len });
            _ = call(.close, .{console});
        }
    }
    if (options & LOG_PERROR != 0) _ = call(.write, .{ 2, for_people.ptr, for_people.len });
}

fn lostConnection() bool {
    return sys.errnoIs(.CONNREFUSED) or sys.errnoIs(.CONNRESET) or sys.errnoIs(.NOTCONN) or sys.errnoIs(.PIPE);
}

fn vsyslog(priority: c_int, format: [*:0]const u8, ap: sys.VaArg) callconv(.c) void {
    const level: u5 = @intCast(priority & 7);
    if (mask & (@as(c_int, 1) << level) == 0 or priority & ~@as(c_int, 0x3ff) != 0) return;
    const state = enter();
    defer leave(state);
    writeMessage(priority, format, ap);
}

fn syslog(priority: c_int, format: [*:0]const u8, ...) callconv(.c) void {
    var ap = @cVaStart();
    vsyslog(priority, format, sys.vaArg(&ap));
    @cVaEnd(&ap);
}

test writeHeader {
    var buf: [128]u8 = undefined;
    const len, const readable = writeHeader(&buf, 14, 1762333687, "cron", 77);
    try std.testing.expectEqualStrings("<14>Nov  5 09:08:07 cron[77]: ", buf[0..len]);
    try std.testing.expectEqualStrings("cron[77]: ", buf[readable..len]);
    const plain, _ = writeHeader(&buf, 8, 0, "", 0);
    try std.testing.expectEqualStrings("<8>Jan  1 00:00:00 : ", buf[0..plain]);
}
