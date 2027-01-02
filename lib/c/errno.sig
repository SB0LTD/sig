//! musl's `errno` folder: where the last error is, and what the errors are called.

const builtin = @import("builtin");
const std = @import("std");
const E = std.os.linux.E;

const symbol = @import("../c.sig").symbol;

const internal = @import("internal.sig");

/// The translation of a text in a category of a locale.
extern "c" fn __lctrans([*:0]const u8, ?*const internal.struct___locale_map) [*:0]u8;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&__errno_location, "__errno_location");
        symbol(&__errno_location, "___errno_location");
        symbol(&strerror, "strerror");
        symbol(&strerror_l, "strerror_l");
        symbol(&strerror_l, "__strerror_l");
    }
}

fn __errno_location() callconv(.c) *c_int {
    return &internal.__pthread_self().errno_val;
}

const unknown = "No error information";

const messages = [_]struct { E, [:0]const u8 }{
    .{ .ILSEQ, "Illegal byte sequence" },
    .{ .DOM, "Domain error" },
    .{ .RANGE, "Result not representable" },
    .{ .NOTTY, "Not a tty" },
    .{ .ACCES, "Permission denied" },
    .{ .PERM, "Operation not permitted" },
    .{ .NOENT, "No such file or directory" },
    .{ .SRCH, "No such process" },
    .{ .EXIST, "File exists" },
    .{ .OVERFLOW, "Value too large for data type" },
    .{ .NOSPC, "No space left on device" },
    .{ .NOMEM, "Out of memory" },
    .{ .BUSY, "Resource busy" },
    .{ .INTR, "Interrupted system call" },
    .{ .AGAIN, "Resource temporarily unavailable" },
    .{ .SPIPE, "Invalid seek" },
    .{ .XDEV, "Cross-device link" },
    .{ .ROFS, "Read-only file system" },
    .{ .NOTEMPTY, "Directory not empty" },
    .{ .CONNRESET, "Connection reset by peer" },
    .{ .TIMEDOUT, "Operation timed out" },
    .{ .CONNREFUSED, "Connection refused" },
    .{ .HOSTDOWN, "Host is down" },
    .{ .HOSTUNREACH, "Host is unreachable" },
    .{ .ADDRINUSE, "Address in use" },
    .{ .PIPE, "Broken pipe" },
    .{ .IO, "I/O error" },
    .{ .NXIO, "No such device or address" },
    .{ .NOTBLK, "Block device required" },
    .{ .NODEV, "No such device" },
    .{ .NOTDIR, "Not a directory" },
    .{ .ISDIR, "Is a directory" },
    .{ .TXTBSY, "Text file busy" },
    .{ .NOEXEC, "Exec format error" },
    .{ .INVAL, "Invalid argument" },
    .{ .@"2BIG", "Argument list too long" },
    .{ .LOOP, "Symbolic link loop" },
    .{ .NAMETOOLONG, "Filename too long" },
    .{ .NFILE, "Too many open files in system" },
    .{ .MFILE, "No file descriptors available" },
    .{ .BADF, "Bad file descriptor" },
    .{ .CHILD, "No child process" },
    .{ .FAULT, "Bad address" },
    .{ .FBIG, "File too large" },
    .{ .MLINK, "Too many links" },
    .{ .NOLCK, "No locks available" },
    .{ .DEADLK, "Resource deadlock would occur" },
    .{ .NOTRECOVERABLE, "State not recoverable" },
    .{ .OWNERDEAD, "Previous owner died" },
    .{ .CANCELED, "Operation canceled" },
    .{ .NOSYS, "Function not implemented" },
    .{ .NOMSG, "No message of desired type" },
    .{ .IDRM, "Identifier removed" },
    .{ .NOSTR, "Device not a stream" },
    .{ .NODATA, "No data available" },
    .{ .TIME, "Device timeout" },
    .{ .NOSR, "Out of streams resources" },
    .{ .NOLINK, "Link has been severed" },
    .{ .PROTO, "Protocol error" },
    .{ .BADMSG, "Bad message" },
    .{ .BADFD, "File descriptor in bad state" },
    .{ .NOTSOCK, "Not a socket" },
    .{ .DESTADDRREQ, "Destination address required" },
    .{ .MSGSIZE, "Message too large" },
    .{ .PROTOTYPE, "Protocol wrong type for socket" },
    .{ .NOPROTOOPT, "Protocol not available" },
    .{ .PROTONOSUPPORT, "Protocol not supported" },
    .{ .SOCKTNOSUPPORT, "Socket type not supported" },
    .{ .OPNOTSUPP, "Not supported" },
    .{ .PFNOSUPPORT, "Protocol family not supported" },
    .{ .AFNOSUPPORT, "Address family not supported by protocol" },
    .{ .ADDRNOTAVAIL, "Address not available" },
    .{ .NETDOWN, "Network is down" },
    .{ .NETUNREACH, "Network unreachable" },
    .{ .NETRESET, "Connection reset by network" },
    .{ .CONNABORTED, "Connection aborted" },
    .{ .NOBUFS, "No buffer space available" },
    .{ .ISCONN, "Socket is connected" },
    .{ .NOTCONN, "Socket not connected" },
    .{ .SHUTDOWN, "Cannot send after socket shutdown" },
    .{ .ALREADY, "Operation already in progress" },
    .{ .INPROGRESS, "Operation in progress" },
    .{ .STALE, "Stale file handle" },
    .{ .REMOTEIO, "Remote I/O error" },
    .{ .DQUOT, "Quota exceeded" },
    .{ .NOMEDIUM, "No medium found" },
    .{ .MEDIUMTYPE, "Wrong medium type" },
    .{ .MULTIHOP, "Multihop attempted" },
    .{ .NOKEY, "Required key not available" },
    .{ .KEYEXPIRED, "Key has expired" },
    .{ .KEYREVOKED, "Key has been revoked" },
    .{ .KEYREJECTED, "Key was rejected by service" },
};

/// On MIPS one error has a number far from the others, by an old mistake.
const last = blk: {
    var max: u16 = 0;
    for (messages) |m| {
        if (m[0] != .DQUOT) max = @max(max, @backingInt(m[0]));
    }
    break :blk @max(max, if (@backingInt(E.DQUOT) < 256) @backingInt(E.DQUOT) else 0);
};

/// The messages one after the other, and where that of each number starts: no pointers, so that
/// nothing is to relocate. At 0 is the one for unknown numbers.
const text = blk: {
    @setEvalBranchQuota(20000);
    var all: [:0]const u8 = unknown;
    for (messages) |m| all = all ++ "\x00" ++ m[1];
    break :blk all;
};
const starts = blk: {
    @setEvalBranchQuota(20000);
    var table: [last + 1]u16 = @splat(0);
    var at: u16 = unknown.len + 1;
    for (messages) |m| {
        if (@backingInt(m[0]) <= last) table[@backingInt(m[0])] = at;
        at += m[1].len + 1;
    }
    break :blk table;
};
const quota_start = blk: {
    @setEvalBranchQuota(20000);
    var at: u16 = unknown.len + 1;
    for (messages) |m| {
        if (m[0] == .DQUOT) break :blk at;
        at += m[1].len + 1;
    }
    unreachable;
};

fn message(err: c_int) [*:0]const u8 {
    const start = if (err == @backingInt(E.DQUOT))
        quota_start
    else if (err >= 0 and err <= last)
        starts[@intCast(err)]
    else
        0;
    return text[start..].ptr;
}

fn strerror_l(err: c_int, locale: internal.locale_t) callconv(.c) [*:0]u8 {
    const LC_MESSAGES = 5;
    return __lctrans(message(err), locale.?.cat[LC_MESSAGES]);
}

fn strerror(err: c_int) callconv(.c) [*:0]u8 {
    return strerror_l(err, internal.currentLocale());
}

test message {
    const expect = std.testing.expectEqualStrings;
    try expect(unknown, std.mem.span(message(0)));
    try expect(unknown, std.mem.span(message(-1)));
    try expect(unknown, std.mem.span(message(100000)));
    try expect("Illegal byte sequence", std.mem.span(message(@backingInt(E.ILSEQ))));
    try expect("No such file or directory", std.mem.span(message(@backingInt(E.NOENT))));
    try expect("Argument list too long", std.mem.span(message(7)));
    try expect("Quota exceeded", std.mem.span(message(@backingInt(E.DQUOT))));
    try expect("Key was rejected by service", std.mem.span(message(@backingInt(E.KEYREJECTED))));
}
