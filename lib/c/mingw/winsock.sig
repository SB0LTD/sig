//! What mingw-w64 adds to Winsock: the IPv6 constants, the address checks of `ws2tcpip.h` as functions,
//! `gai_strerror`, and the functions of `wspiapi.h`, which do the work of `getaddrinfo` on a Windows
//! that does not have it.
//!
//! The functions of mingw-w64 that this replaces are in the public domain.

const builtin = @import("builtin");
const std = @import("std");
const symbol = @import("../../c.sig").symbol;

comptime {
    if (builtin.target.isMinGW()) {
        symbol(&in6addr_any, "in6addr_any");
        symbol(&in6addr_loopback, "in6addr_loopback");

        symbol(&addrEqual, "IN6_ADDR_EQUAL");
        symbol(&isUnspecified, "IN6_IS_ADDR_UNSPECIFIED");
        symbol(&isLoopback, "IN6_IS_ADDR_LOOPBACK");
        symbol(&isMulticast, "IN6_IS_ADDR_MULTICAST");
        symbol(&isLinkLocal, "IN6_IS_ADDR_LINKLOCAL");
        symbol(&isSiteLocal, "IN6_IS_ADDR_SITELOCAL");
        symbol(&isV4Mapped, "IN6_IS_ADDR_V4MAPPED");
        symbol(&isV4Compatible, "IN6_IS_ADDR_V4COMPAT");
        symbol(&IsMulticastScope(1).check, "IN6_IS_ADDR_MC_NODELOCAL");
        symbol(&IsMulticastScope(2).check, "IN6_IS_ADDR_MC_LINKLOCAL");
        symbol(&IsMulticastScope(5).check, "IN6_IS_ADDR_MC_SITELOCAL");
        symbol(&IsMulticastScope(8).check, "IN6_IS_ADDR_MC_ORGLOCAL");
        symbol(&IsMulticastScope(0xe).check, "IN6_IS_ADDR_MC_GLOBAL");
        symbol(&setUnspecified, "IN6_SET_ADDR_UNSPECIFIED");
        symbol(&setLoopback, "IN6_SET_ADDR_LOOPBACK");
        symbol(&socketIsAny, "IN6ADDR_ISANY");
        symbol(&socketIsLoopback, "IN6ADDR_ISLOOPBACK");
        symbol(&socketSetAny, "IN6ADDR_SETANY");
        symbol(&socketSetLoopback, "IN6ADDR_SETLOOPBACK");

        symbol(&gai_strerrorA, "gai_strerrorA");
        symbol(&gai_strerrorW, "gai_strerrorW");

        symbol(&WspiapiStrdup, "WspiapiStrdup");
        symbol(&WspiapiParseV4Address, "WspiapiParseV4Address");
        symbol(&WspiapiNewAddrInfo, "WspiapiNewAddrInfo");
        symbol(&WspiapiQueryDNS, "WspiapiQueryDNS");
        symbol(&WspiapiLookupNode, "WspiapiLookupNode");
        symbol(&WspiapiClone, "WspiapiClone");
        symbol(&WspiapiLegacyFreeAddrInfo, "WspiapiLegacyFreeAddrInfo");
        symbol(&WspiapiLegacyGetAddrInfo, "WspiapiLegacyGetAddrInfo");
        symbol(&WspiapiLegacyGetNameInfo, "WspiapiLegacyGetNameInfo");
        symbol(&WspiapiLoad, "WspiapiLoad");
        symbol(&WspiapiGetAddrInfo, "WspiapiGetAddrInfo");
        symbol(&WspiapiGetNameInfo, "WspiapiGetNameInfo");
        symbol(&WspiapiFreeAddrInfo, "WspiapiFreeAddrInfo");
    }
}

// IPv6 addresses.

const Address = extern struct {
    bytes: [16]u8 align(2),

    const any: Address = .{ .bytes = @splat(0) };
    const loopback: Address = .{ .bytes = @as([15]u8, @splat(0)) ++ .{1} };

    fn eql(a: *const Address, b: *const Address) bool {
        return std.mem.eql(u8, &a.bytes, &b.bytes);
    }
};

const in6addr_any = Address.any;
const in6addr_loopback = Address.loopback;

const AF_INET6 = 23;

/// sockaddr_in6
const Socket6 = extern struct {
    family: c_short = AF_INET6,
    port: u16 = 0,
    flow_info: u32 = 0,
    address: Address,
    scope_id: u32 = 0,
};

fn addrEqual(a: *const Address, b: *const Address) callconv(.c) c_int {
    return @intFromBool(a.eql(b));
}

fn isUnspecified(a: *const Address) callconv(.c) c_int {
    return @intFromBool(a.eql(&Address.any));
}

fn isLoopback(a: *const Address) callconv(.c) c_int {
    return @intFromBool(a.eql(&Address.loopback));
}

fn isMulticast(a: *const Address) callconv(.c) c_int {
    return @intFromBool(a.bytes[0] == 0xff);
}

fn isLinkLocal(a: *const Address) callconv(.c) c_int {
    return @intFromBool(a.bytes[0] == 0xfe and a.bytes[1] & 0xc0 == 0x80);
}

fn isSiteLocal(a: *const Address) callconv(.c) c_int {
    return @intFromBool(a.bytes[0] == 0xfe and a.bytes[1] & 0xc0 == 0xc0);
}

fn isV4Mapped(a: *const Address) callconv(.c) c_int {
    return @intFromBool(std.mem.allEqual(u8, a.bytes[0..10], 0) and a.bytes[10] == 0xff and a.bytes[11] == 0xff);
}

/// An IPv4 address after zeros, but neither `::` nor `::1`.
fn isV4Compatible(a: *const Address) callconv(.c) c_int {
    return @intFromBool(std.mem.allEqual(u8, a.bytes[0..12], 0) and
        !(std.mem.allEqual(u8, a.bytes[12..15], 0) and a.bytes[15] <= 1));
}

fn IsMulticastScope(comptime scope: u4) type {
    return struct {
        fn check(a: *const Address) callconv(.c) c_int {
            return @intFromBool(a.bytes[0] == 0xff and a.bytes[1] & 0xf == scope);
        }
    };
}

fn setUnspecified(a: *Address) callconv(.c) void {
    a.* = .any;
}

fn setLoopback(a: *Address) callconv(.c) void {
    a.* = .loopback;
}

fn socketIsAny(a: *const Socket6) callconv(.c) c_int {
    return @intFromBool(a.family == AF_INET6 and a.address.eql(&Address.any));
}

fn socketIsLoopback(a: *const Socket6) callconv(.c) c_int {
    return @intFromBool(a.family == AF_INET6 and a.address.eql(&Address.loopback));
}

fn socketSetAny(a: *Socket6) callconv(.c) void {
    a.* = .{ .address = .any };
}

fn socketSetLoopback(a: *Socket6) callconv(.c) void {
    a.* = .{ .address = .loopback };
}

// Error messages.

const error_len = 1024; // GAI_STRERROR_BUFFER_SIZE
var error_bytes: [error_len + 1]u8 = @splat(0);
var error_text: [error_len + 1:0]u16 = @splat(0);

extern "c" fn wcstombs(to: ?[*]u8, from: [*:0]const u16, len: usize) usize;
extern "kernel32" fn FormatMessageW(
    flags: u32,
    source: ?*const anyopaque,
    message: u32,
    language: u32,
    to: [*]u16,
    len: u32,
    args: ?*anyopaque,
) callconv(.winapi) u32;

fn gai_strerrorA(code: c_int) callconv(.c) [*]u8 {
    _ = wcstombs(&error_bytes, gai_strerrorW(code), error_bytes.len);
    return &error_bytes;
}

fn gai_strerrorW(code: c_int) callconv(.c) [*:0]u16 {
    const from_system = 0x1000;
    const ignore_inserts = 0x200;
    const no_line_breaks = 0xff;
    const user_language = 1 << 10; // MAKELANGID(LANG_NEUTRAL, SUBLANG_DEFAULT)
    _ = FormatMessageW(
        from_system | ignore_inserts | no_line_breaks,
        null,
        @bitCast(code),
        user_language,
        &error_text,
        error_len,
        null,
    );
    return &error_text;
}

// wspiapi.h. The functions of Winsock have no library here: a program that uses these brings ws2_32.

extern fn WSAGetLastError() callconv(.winapi) c_int;
extern fn WSASetLastError(code: c_int) callconv(.winapi) void;
extern fn gethostbyname(name: [*:0]const u8) callconv(.winapi) ?*const Host;
extern fn gethostbyaddr(address: *const u32, len: c_int, family: c_int) callconv(.winapi) ?*const Host;
extern fn getservbyname(name: [*:0]const u8, protocol: ?[*:0]const u8) callconv(.winapi) ?*const Service;
extern fn getservbyport(port: c_int, protocol: ?[*:0]const u8) callconv(.winapi) ?*const Service;
extern fn inet_addr(text: [*:0]const u8) callconv(.winapi) u32;
extern fn inet_ntoa(address: InAddr) callconv(.winapi) [*:0]const u8;

extern "c" fn calloc(count: usize, size: usize) ?*anyopaque;
extern "c" fn free(memory: ?*anyopaque) void;
extern "c" fn strtoul(text: [*:0]const u8, end: ?*[*:0]const u8, base: c_int) c_ulong;

extern "kernel32" fn GetSystemDirectoryA(to: [*]u8, len: u32) callconv(.winapi) u32;
extern "kernel32" fn LoadLibraryA(path: [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn FreeLibrary(library: *anyopaque) callconv(.winapi) c_int;
extern "kernel32" fn GetProcAddress(library: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?Proc;

/// FARPROC
const Proc = *const fn () callconv(.winapi) void;

/// in_addr. C passes it by value, and as a structure.
const InAddr = extern struct { address: u32 };

/// hostent
const Host = extern struct {
    name: ?[*:0]const u8,
    aliases: ?[*:null]const ?[*:0]const u8,
    family: c_short,
    len: c_short,
    addresses: [*:null]const ?*align(1) const u32,
};

/// servent
const Service = if (@sizeOf(usize) == 8) extern struct {
    name: ?[*:0]const u8,
    aliases: ?[*:null]const ?[*:0]const u8,
    protocol: ?[*:0]const u8,
    port: u16,
} else extern struct {
    name: ?[*:0]const u8,
    aliases: ?[*:null]const ?[*:0]const u8,
    port: u16,
    protocol: ?[*:0]const u8,
};

/// sockaddr_in. The port and the address have the byte order of the network.
const Socket4 = extern struct {
    family: u16 = AF_INET,
    port: u16,
    address: u32,
    zero: [8]u8 = @splat(0),
};

/// addrinfo
const AddrInfo = extern struct {
    flags: c_int = 0,
    family: c_int = AF_INET,
    socket_type: c_int,
    protocol: c_int,
    address_len: usize = @sizeOf(Socket4),
    canonical_name: ?[*:0]u8 = null,
    address: ?*Socket4,
    next: ?*AddrInfo = null,
};

const AF_UNSPEC = 0;
const AF_INET = 2;
const SOCK_STREAM = 1;
const SOCK_DGRAM = 2;
const SOCK_RAW = 3;

// Flags of addrinfo
const AI_PASSIVE = 1;
const AI_CANONNAME = 2;
const AI_NUMERICHOST = 4;

// Flags of getnameinfo
const NI_NOFQDN = 1;
const NI_NUMERICHOST = 2;
const NI_NAMEREQD = 4;
const NI_NUMERICSERV = 8;
const NI_DGRAM = 16;

/// Errors of getaddrinfo are those of Winsock.
const EAI = struct {
    const MEMORY = 8;
    const BADFLAGS = 10022;
    const SOCKTYPE = 10044;
    const FAMILY = 10047;
    const SERVICE = 10109;
    const NONAME = 11001;
    const AGAIN = 11002;
    const FAIL = 11003;
    const NODATA = 11004;
};

const name_len = 1025; // NI_MAXHOST

/// Copies with the 0 at the end, or not at all if that does not fit.
fn copyName(to: [*]u8, len: usize, name: []const u8) c_int {
    if (len <= name.len) return EAI.FAIL;
    @memcpy(to[0..name.len], name);
    to[name.len] = 0;
    return 0;
}

fn WspiapiStrdup(string: ?[*:0]const u8) callconv(.winapi) ?[*:0]u8 {
    const from = std.mem.span(string orelse return null);
    const to: [*]u8 = @ptrCast(calloc(1, from.len + 1) orelse return null);
    @memcpy(to[0..from.len], from);
    return to[0..from.len :0];
}

fn WspiapiParseV4Address(text: [*:0]const u8, address: *u32) callconv(.winapi) c_int {
    if (std.mem.count(u8, std.mem.span(text), ".") != 3) return 0;
    const parsed = inet_addr(text);
    if (parsed == 0xffff_ffff) return 0;
    address.* = parsed;
    return 1;
}

fn WspiapiNewAddrInfo(socket_type: c_int, protocol: c_int, port: u16, address: u32) callconv(.winapi) ?*AddrInfo {
    const info: *AddrInfo = @ptrCast(@alignCast(calloc(1, @sizeOf(AddrInfo)) orelse return null));
    const socket: *Socket4 = @ptrCast(@alignCast(calloc(1, @sizeOf(Socket4)) orelse {
        free(info);
        return null;
    }));
    socket.* = .{ .port = port, .address = address };
    info.* = .{ .socket_type = socket_type, .protocol = protocol, .address = socket };
    return info;
}

/// Gives the name that the host really has in `alias`. That and no address is a success too.
fn WspiapiQueryDNS(
    node: [*:0]const u8,
    socket_type: c_int,
    protocol: c_int,
    port: u16,
    alias: [*]u8,
    result: *?*AddrInfo,
) callconv(.winapi) c_int {
    result.* = null;
    alias[0] = 0;
    const host = gethostbyname(node) orelse return switch (WSAGetLastError()) {
        EAI.AGAIN => EAI.AGAIN,
        EAI.FAIL => EAI.FAIL,
        EAI.NODATA => EAI.NODATA,
        else => EAI.NONAME,
    };
    if (host.family == AF_INET and host.len == @sizeOf(u32)) {
        var last = result;
        var n: usize = 0;
        while (host.addresses[n]) |address| : (n += 1) {
            const info = WspiapiNewAddrInfo(socket_type, protocol, port, address.*) orelse return EAI.MEMORY;
            last.* = info;
            last = &info.next;
        }
    }
    const name = std.mem.span(host.name orelse "");
    const len = @min(name.len, name_len - 1);
    @memcpy(alias[0..len], name[0..len]);
    alias[len] = 0;
    return 0;
}

fn WspiapiLookupNode(
    node: [*:0]const u8,
    socket_type: c_int,
    protocol: c_int,
    port: u16,
    with_name: c_int,
    result: *?*AddrInfo,
) callconv(.winapi) c_int {
    var buffers: [2][name_len:0]u8 = @splat(@splat(0));
    var name: [*:0]u8 = &buffers[0];
    var alias: [*:0]u8 = &buffers[1];
    const given = std.mem.span(node);
    const len = @min(given.len, name_len - 1);
    @memcpy(name[0..len], given[0..len]);

    var aliases: usize = 0;
    while (true) {
        const err = WspiapiQueryDNS(node, socket_type, protocol, port, alias, result);
        if (err != 0) return err;
        if (result.* != null) break;
        aliases += 1;
        if (alias[0] == 0 or aliases == 16 or std.mem.eql(u8, std.mem.span(name), std.mem.span(alias))) return EAI.FAIL;
        std.mem.swap([*:0]u8, &name, &alias);
    }
    if (with_name != 0) {
        result.*.?.canonical_name = WspiapiStrdup(alias) orelse return EAI.MEMORY;
    }
    return 0;
}

/// Puts one for datagrams after each address.
fn WspiapiClone(port: u16, first: ?*AddrInfo) callconv(.winapi) c_int {
    var info = first;
    while (info) |stream| {
        const datagram = WspiapiNewAddrInfo(SOCK_DGRAM, stream.protocol, port, stream.address.?.address) orelse
            return EAI.MEMORY;
        datagram.next = stream.next;
        stream.next = datagram;
        info = datagram.next;
    }
    return 0;
}

fn WspiapiLegacyFreeAddrInfo(first: ?*AddrInfo) callconv(.winapi) void {
    var rest = first;
    while (rest) |info| {
        rest = info.next;
        free(info.canonical_name);
        free(info.address);
        free(info);
    }
}

fn WspiapiLegacyGetAddrInfo(
    node: ?[*:0]const u8,
    service: ?[*:0]const u8,
    hints: ?*const AddrInfo,
    result: *?*AddrInfo,
) callconv(.winapi) c_int {
    result.* = null;
    if (node == null and service == null) return EAI.NONAME;

    var flags: c_int = 0;
    var socket_type: c_int = 0;
    var protocol: c_int = 0;
    if (hints) |given| {
        if (given.address_len != 0 or given.canonical_name != null or given.address != null or given.next != null)
            return EAI.FAIL;
        flags = given.flags;
        if (flags & AI_CANONNAME != 0 and node == null) return EAI.BADFLAGS;
        if (given.family != AF_UNSPEC and given.family != AF_INET) return EAI.FAMILY;
        socket_type = given.socket_type;
        switch (socket_type) {
            0, SOCK_STREAM, SOCK_DGRAM, SOCK_RAW => {},
            else => return EAI.SOCKTYPE,
        }
        protocol = given.protocol;
    }

    var port: u16 = 0;
    var udp_port: u16 = 0;
    // Whether the caller gets streams and datagrams.
    var both = false;
    if (service) |name| {
        var end = name;
        const number = strtoul(name, &end, 10);
        if (end[0] == 0) {
            port = std.mem.nativeToBig(u16, @truncate(number));
            udp_port = port;
            if (socket_type == 0) {
                both = true;
                socket_type = SOCK_STREAM;
            }
        } else {
            var tcp_port: u16 = 0;
            if (socket_type == 0 or socket_type == SOCK_DGRAM) if (getservbyname(name, "udp")) |found| {
                udp_port = found.port;
                port = udp_port;
            };
            if (socket_type == 0 or socket_type == SOCK_STREAM) if (getservbyname(name, "tcp")) |found| {
                tcp_port = found.port;
                port = tcp_port;
            };
            if (port == 0) return if (socket_type != 0) EAI.SERVICE else EAI.NONAME;
            if (socket_type == 0) {
                socket_type = if (tcp_port != 0) SOCK_STREAM else SOCK_DGRAM;
                both = tcp_port != 0 and udp_port != 0;
            }
        }
    }

    var err = lookUp(node, flags, socket_type, protocol, port, result);
    if (err == 0 and both) err = WspiapiClone(udp_port, result.*);
    if (err != 0) {
        WspiapiLegacyFreeAddrInfo(result.*);
        result.* = null;
    }
    return err;
}

fn lookUp(node: ?[*:0]const u8, flags: c_int, socket_type: c_int, protocol: c_int, port: u16, result: *?*AddrInfo) c_int {
    const name = node orelse {
        const address: u32 = if (flags & AI_PASSIVE != 0) 0 else 0x7f00_0001;
        result.* = WspiapiNewAddrInfo(socket_type, protocol, port, std.mem.nativeToBig(u32, address));
        return if (result.* == null) EAI.MEMORY else 0;
    };
    var address: u32 = undefined;
    if (WspiapiParseV4Address(name, &address) != 0) {
        const info = WspiapiNewAddrInfo(socket_type, protocol, port, address) orelse return EAI.MEMORY;
        result.* = info;
        info.flags |= AI_NUMERICHOST;
        if (flags & AI_CANONNAME != 0) {
            info.canonical_name = WspiapiStrdup(inet_ntoa(.{ .address = address })) orelse return EAI.MEMORY;
        }
        return 0;
    }
    if (flags & AI_NUMERICHOST != 0) return EAI.NONAME;
    return WspiapiLookupNode(name, socket_type, protocol, port, flags & AI_CANONNAME, result);
}

fn WspiapiLegacyGetNameInfo(
    given: ?*const Socket4,
    socket_len: c_int,
    node: ?[*]u8,
    node_len: usize,
    service: ?[*]u8,
    service_len: usize,
    flags: c_int,
) callconv(.winapi) c_int {
    const socket = given orelse return EAI.FAIL;
    if (socket_len < @sizeOf(Socket4)) return EAI.FAIL;
    if (socket.family != AF_INET) return EAI.FAMILY;
    const node_out = if (node_len != 0) node else null;
    const service_out = if (service_len != 0) service else null;
    if (node_out == null and service_out == null) return EAI.NONAME;
    if (flags & NI_NUMERICHOST != 0 and flags & NI_NAMEREQD != 0) return EAI.BADFLAGS;

    if (service_out) |out| {
        var digits: [5]u8 = undefined;
        const name = serviceName(socket.port, flags) orelse decimal(&digits, std.mem.bigToNative(u16, socket.port));
        const err = copyName(out, service_len, name);
        if (err != 0) return err;
    }
    if (node_out) |out| {
        const name = if (flags & NI_NUMERICHOST != 0) null else hostName(socket.address, flags);
        if (name == null and flags & NI_NAMEREQD != 0) return switch (WSAGetLastError()) {
            EAI.AGAIN => EAI.AGAIN,
            EAI.FAIL => EAI.FAIL,
            else => EAI.NONAME,
        };
        return copyName(out, node_len, name orelse std.mem.span(inet_ntoa(.{ .address = socket.address })));
    }
    return 0;
}

fn serviceName(port: u16, flags: c_int) ?[]const u8 {
    if (flags & NI_NUMERICSERV != 0) return null;
    const service = getservbyport(port, if (flags & NI_DGRAM != 0) "udp" else null) orelse return null;
    return std.mem.span(service.name orelse return null);
}

fn hostName(address: u32, flags: c_int) ?[]const u8 {
    const host = gethostbyaddr(&address, @sizeOf(u32), AF_INET) orelse return null;
    const name = std.mem.span(host.name orelse return null);
    if (flags & NI_NOFQDN == 0) return name;
    return name[0 .. std.mem.findScalar(u8, name, '.') orelse name.len];
}

fn decimal(digits: *[5]u8, number: u16) []const u8 {
    var start: usize = digits.len;
    var rest = number;
    while (true) {
        start -= 1;
        digits[start] = '0' + @as(u8, @intCast(rest % 10));
        rest /= 10;
        if (rest == 0) return digits[start..];
    }
}

/// The three functions, first ours, and those of Windows when they have been found.
var functions = [_]Proc{
    @ptrCast(&WspiapiLegacyGetAddrInfo),
    @ptrCast(&WspiapiLegacyGetNameInfo),
    @ptrCast(&WspiapiLegacyFreeAddrInfo),
};
const function_names = [_][*:0]const u8{ "getaddrinfo", "getnameinfo", "freeaddrinfo" };
var functions_loaded = false;

/// Gives getaddrinfo for 0, getnameinfo for 1 and freeaddrinfo for 2.
fn WspiapiLoad(number: u16) callconv(.winapi) Proc {
    if (!@atomicLoad(bool, &functions_loaded, .acquire)) {
        for ([_][]const u8{ "\\ws2_32", "\\wship6" }) |file| {
            const library = loadSystemLibrary(file) orelse continue;
            if (GetProcAddress(library, function_names[0]) == null) {
                _ = FreeLibrary(library);
                continue;
            }
            // All three from one library, or none.
            var found: [function_names.len]Proc = undefined;
            const complete = for (&found, function_names) |*function, name| {
                function.* = GetProcAddress(library, name) orelse break false;
            } else true;
            if (complete) {
                functions = found;
            } else {
                _ = FreeLibrary(library);
            }
            break;
        }
        @atomicStore(bool, &functions_loaded, true, .release);
    }
    return functions[number];
}

fn loadSystemLibrary(file: []const u8) ?*anyopaque {
    const max_path = 260;
    var path: [max_path + 16]u8 = undefined;
    const len = GetSystemDirectoryA(&path, max_path);
    if (len == 0 or len > max_path) return null;
    @memcpy(path[len..][0..file.len], file);
    path[len + file.len] = 0;
    return LoadLibraryA(path[0 .. len + file.len :0]);
}

fn WspiapiGetAddrInfo(
    node: ?[*:0]const u8,
    service: ?[*:0]const u8,
    hints: ?*const AddrInfo,
    result: *?*AddrInfo,
) callconv(.winapi) c_int {
    const function: *const @TypeOf(WspiapiLegacyGetAddrInfo) = @ptrCast(WspiapiLoad(0));
    const err = function(node, service, hints, result);
    WSASetLastError(err);
    return err;
}

fn WspiapiGetNameInfo(
    socket: ?*const Socket4,
    socket_len: c_int,
    node: ?[*]u8,
    node_len: usize,
    service: ?[*]u8,
    service_len: usize,
    flags: c_int,
) callconv(.winapi) c_int {
    const function: *const @TypeOf(WspiapiLegacyGetNameInfo) = @ptrCast(WspiapiLoad(1));
    const err = function(socket, socket_len, node, node_len, service, service_len, flags);
    WSASetLastError(err);
    return err;
}

fn WspiapiFreeAddrInfo(info: ?*AddrInfo) callconv(.winapi) void {
    const function: *const @TypeOf(WspiapiLegacyFreeAddrInfo) = @ptrCast(WspiapiLoad(2));
    function(info);
}

test "IPv6 addresses" {
    const link_local: Address = .{ .bytes = .{ 0xfe, 0x80 } ++ @as([14]u8, @splat(1)) };
    const mapped: Address = .{ .bytes = @as([10]u8, @splat(0)) ++ .{ 0xff, 0xff, 10, 0, 0, 1 } };
    const compatible: Address = .{ .bytes = @as([12]u8, @splat(0)) ++ .{ 10, 0, 0, 1 } };
    const all_nodes: Address = .{ .bytes = .{ 0xff, 2 } ++ @as([13]u8, @splat(0)) ++ .{1} };

    try std.testing.expectEqual(1, isUnspecified(&Address.any));
    try std.testing.expectEqual(0, isUnspecified(&Address.loopback));
    try std.testing.expectEqual(1, isLoopback(&Address.loopback));
    try std.testing.expectEqual(1, isLinkLocal(&link_local));
    try std.testing.expectEqual(0, isSiteLocal(&link_local));
    try std.testing.expectEqual(1, isV4Mapped(&mapped));
    try std.testing.expectEqual(0, isV4Compatible(&mapped));
    try std.testing.expectEqual(1, isV4Compatible(&compatible));
    try std.testing.expectEqual(0, isV4Compatible(&Address.any));
    try std.testing.expectEqual(0, isV4Compatible(&Address.loopback));
    try std.testing.expectEqual(1, isMulticast(&all_nodes));
    try std.testing.expectEqual(1, IsMulticastScope(2).check(&all_nodes));
    try std.testing.expectEqual(0, IsMulticastScope(5).check(&all_nodes));

    var socket: Socket6 = undefined;
    socketSetLoopback(&socket);
    try std.testing.expectEqual(1, socketIsLoopback(&socket));
    try std.testing.expectEqual(28, @sizeOf(Socket6));
}

test decimal {
    var digits: [5]u8 = undefined;
    try std.testing.expectEqualStrings("0", decimal(&digits, 0));
    try std.testing.expectEqualStrings("65535", decimal(&digits, 65535));
}
