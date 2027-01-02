//! `h_errno`, and the messages for its values and those of `getaddrinfo`.

const builtin = @import("builtin");
const std = @import("std");

const common = @import("common.sig");
const internal = @import("../internal.sig");
const symbol = common.symbol;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&gai_strerror, "gai_strerror");
        symbol(&hstrerror, "hstrerror");
        symbol(&herror, "herror");
        symbol(&h_errno, "h_errno");
        symbol(&__h_errno_location, "__h_errno_location");
    }
}

/// The values of `h_errno`.
pub const HostError = enum(c_int) {
    host_not_found = 1,
    try_again = 2,
    no_recovery = 3,
    no_data = 4,
};

const host_messages = [_][*:0]const u8{
    "Host not found",
    "Try again",
    "Non-recoverable error",
    "Address not available",
};

/// From -1 downwards.
const gai_messages = [_][*:0]const u8{
    "Invalid flags",
    "Name does not resolve",
    "Try again",
    "Non-recoverable error",
    "Name has no usable address",
    "Unrecognized address family or invalid length",
    "Unrecognized socket type",
    "Unrecognized service",
    "Unknown error",
    "Out of memory",
    "System error",
    "Overflow",
};

fn message(list: []const [*:0]const u8, number: c_int) [*:0]const u8 {
    if (number < 1 or number > list.len) return "Unknown error";
    return list[@intCast(number - 1)];
}

fn gai_strerror(code: c_int) callconv(.c) [*:0]const u8 {
    return common.c.__lctrans_cur(message(&gai_messages, 0 -% code));
}

fn hstrerror(code: c_int) callconv(.c) [*:0]const u8 {
    return common.c.__lctrans_cur(message(&host_messages, code));
}

const FILE = opaque {};
const stdio = struct {
    extern "c" const stderr: *FILE;
    extern "c" fn fprintf(file: *FILE, format: [*:0]const u8, ...) c_int;
};

fn herror(prefix: ?[*:0]const u8) callconv(.c) void {
    const text: [*:0]const u8 = prefix orelse "";
    const colon: [*:0]const u8 = if (prefix == null) "" else ": ";
    _ = stdio.fprintf(stdio.stderr, "%s%s%s\n", text, colon, hstrerror(__h_errno_location().*));
}

/// That of the first thread, whose `stack` is null. Old programs use the variable itself.
var h_errno: c_int = 0;

pub fn __h_errno_location() callconv(.c) *c_int {
    const self = internal.__pthread_self();
    return if (self.stack == null) &h_errno else &self.h_errno_val;
}

pub fn setHostError(code: HostError) void {
    __h_errno_location().* = @backingInt(code);
}

test message {
    const expectEqualStrings = std.testing.expectEqualStrings;
    try expectEqualStrings("Invalid flags", std.mem.span(message(&gai_messages, 1)));
    try expectEqualStrings("Overflow", std.mem.span(message(&gai_messages, 12)));
    try expectEqualStrings("Unknown error", std.mem.span(message(&gai_messages, 13)));
    try expectEqualStrings("Unknown error", std.mem.span(message(&host_messages, 0)));
    try expectEqualStrings("Address not available", std.mem.span(message(&host_messages, 4)));
}
