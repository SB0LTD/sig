//! Names of hosts and services to addresses and ports, and back.

const builtin = @import("builtin");
const std = @import("std");

const common = @import("common.sig");
const dns = @import("dns.sig");
const errors = @import("errors.sig");
const inet = @import("inet.sig");
const interfaces = @import("interfaces.sig");
const resolver = @import("resolver.sig");
const sockets = @import("socket.sig");
const symbol = common.symbol;
const AF = common.AF;
const E = common.E;
const IPPROTO_TCP = common.IPPROTO_TCP;
const IPPROTO_UDP = common.IPPROTO_UDP;
const SOCK = common.SOCK;
const Address = resolver.Address;
const HostError = errors.HostError;
const SockAddr = common.SockAddr;
const SockAddrIn = common.SockAddrIn;
const SockAddrIn6 = common.SockAddrIn6;
const Text = common.Text;
const socklen_t = common.socklen_t;
const isSpace = common.isSpace;
const skipTo = common.skipTo;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&getaddrinfo, "getaddrinfo");
        symbol(&freeaddrinfo, "freeaddrinfo");
        symbol(&getnameinfo, "getnameinfo");

        symbol(&gethostbyname, "gethostbyname");
        symbol(&gethostbyname_r, "gethostbyname_r");
        symbol(&gethostbyname2, "gethostbyname2");
        symbol(&gethostbyname2_r, "gethostbyname2_r");
        symbol(&gethostbyaddr, "gethostbyaddr");
        symbol(&gethostbyaddr_r, "gethostbyaddr_r");

        symbol(&getservbyname, "getservbyname");
        symbol(&getservbyname_r, "getservbyname_r");
        symbol(&getservbyport, "getservbyport");
        symbol(&getservbyport_r, "getservbyport_r");
    }
}

/// `EAI_*`
const Eai = enum(c_int) {
    BADFLAGS = -1,
    NONAME = -2,
    AGAIN = -3,
    FAIL = -4,
    NODATA = -5,
    FAMILY = -6,
    SOCKTYPE = -7,
    SERVICE = -8,
    MEMORY = -10,
    SYSTEM = -11,
    OVERFLOW = -12,
};

const AI = struct {
    const PASSIVE = 0x01;
    const CANONNAME = 0x02;
    const NUMERICHOST = 0x04;
    const V4MAPPED = 0x08;
    const ALL = 0x10;
    const ADDRCONFIG = 0x20;
    const NUMERICSERV = 0x400;
};

// Services

const Service = struct {
    port: u16,
    proto: c_int,
    kind: c_int,

    fn tcp(port: u16) Service {
        return .{ .port = port, .proto = IPPROTO_TCP, .kind = SOCK.STREAM };
    }

    fn udp(port: u16) Service {
        return .{ .port = port, .proto = IPPROTO_UDP, .kind = SOCK.DGRAM };
    }
};

fn List(comptime T: type, comptime capacity: usize) type {
    return struct {
        items: [capacity]T = undefined,
        len: usize = 0,

        fn append(list: *@This(), item: T) void {
            list.items[list.len] = item;
            list.len += 1;
        }

        fn slice(list: *@This()) []T {
            return list.items[0..list.len];
        }
    };
}

/// There are never more than 48: a DNS packet of 512 bytes full of IPv4 addresses and one full of IPv6 addresses.
const Addresses = List(Address, 48);
const Services = List(Service, 2);

/// The port and protocol in the part of a line of /etc/services after the name.
fn parseService(text: []const u8) ?Service {
    const number = common.parseNumber(text, 10);
    if (number.end == 0) return null;
    const port = std.math.cast(u16, number.value) orelse return null;
    const proto = text[number.end..];
    if (std.mem.startsWith(u8, proto, "/udp")) return .udp(port);
    if (std.mem.startsWith(u8, proto, "/tcp")) return .tcp(port);
    return null;
}

/// Whether `name` is one of the words of the line.
fn hasWord(line: []const u8, name: []const u8) bool {
    var i: usize = 0;
    while (i <= line.len) {
        i = std.mem.findPos(u8, line, i, name) orelse return false;
        const end = i + name.len;
        if ((i == 0 or isSpace(line[i - 1])) and (end == line.len or isSpace(line[end]))) return true;
        i += 1;
    }
    return false;
}

/// The protocol must be 0, IPPROTO_TCP or IPPROTO_UDP unless the kind of socket is another one. Null on success.
fn findServices(list: *Services, name_or_null: ?[]const u8, wanted_proto: c_int, kind: c_int, flags: c_int) ?Eai {
    var proto = wanted_proto;
    switch (kind) {
        SOCK.STREAM, SOCK.DGRAM => {
            const only: c_int = if (kind == SOCK.STREAM) IPPROTO_TCP else IPPROTO_UDP;
            if (proto == 0) proto = only;
            if (proto != only) return .SERVICE;
        },
        0 => {},
        else => {
            if (name_or_null != null) return .SERVICE;
            // C keeps only a byte of these.
            list.append(.{ .port = 0, .proto = proto & 0xff, .kind = kind & 0xff });
            return null;
        },
    }

    const numeric: ?c_ulong = if (name_or_null) |name| numeric: {
        if (name.len == 0) return .SERVICE;
        const number = common.parseNumber(name, 10);
        break :numeric if (number.end == name.len) number.value else null;
    } else 0;
    if (numeric) |value| {
        const port = std.math.cast(u16, value) orelse return .SERVICE;
        if (proto != IPPROTO_UDP) list.append(.tcp(port));
        if (proto != IPPROTO_TCP) list.append(.udp(port));
        return null;
    }
    if (flags & AI.NUMERICSERV != 0) return .NONAME;

    var file = common.Lines.open("/etc/services") orelse return switch (common.getErrno()) {
        .NOENT, .NOTDIR, .ACCES => .SERVICE,
        else => .SYSTEM,
    };
    defer file.close();
    var buf: [128]u8 = undefined;
    while (list.len < list.items.len) {
        const line = file.nextWithoutComment(&buf) orelse break;
        if (!hasWord(line, name_or_null.?)) continue;
        const service = parseService(line[skipTo(line, 0, true)..]) orelse continue;
        const other: c_int = if (service.proto == IPPROTO_TCP) IPPROTO_UDP else IPPROTO_TCP;
        if (proto != other) list.append(service);
    }
    return if (list.len == 0) .SERVICE else null;
}

// Hosts

fn isValidHostname(name: [:0]const u8) bool {
    if (name.len == 0 or name.len >= 255) return false;
    if (common.c.mbstowcs(null, name.ptr, 0) == std.math.maxInt(usize)) return false;
    return hasHostnameChars(name);
}

fn hasHostnameChars(name: []const u8) bool {
    for (name) |ch| switch (ch) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '.', 0x80...0xff => {},
        else => return false,
    };
    return true;
}

/// The name that the results are for, as text of C.
const Canon = [256]u8;

fn setCanon(canon: *Canon, name: []const u8) void {
    @memcpy(canon[0..name.len], name);
    canon[name.len] = 0;
}

fn addAnyOrLoopback(list: *Addresses, family: c_int, flags: c_int) void {
    const passive = flags & AI.PASSIVE != 0;
    if (family != AF.INET6) list.append(.init4(if (passive) @splat(0) else .{ 127, 0, 0, 1 }));
    if (family != AF.INET) {
        var addr: Address = .init6(@splat(0), 0);
        if (!passive) addr.bytes[15] = 1;
        list.append(addr);
    }
}

fn hostsFile() union(enum) { file: common.Lines, none, failed } {
    return .{ .file = common.Lines.open("/etc/hosts") orelse return switch (common.getErrno()) {
        .NOENT, .NOTDIR, .ACCES => .none,
        else => .failed,
    } };
}

/// Whether `name` is one of the words after the first. A name at the very end, without a newline, does not count.
fn hasHost(line: []const u8, name: []const u8) bool {
    var i: usize = 1;
    while (i < line.len) : (i += 1) {
        i = std.mem.findPos(u8, line, i, name) orelse return false;
        const end = i + name.len;
        if (isSpace(line[i - 1]) and end < line.len and isSpace(line[end])) return true;
    }
    return false;
}

fn findInHosts(list: *Addresses, canon: *Canon, name: []const u8, family: c_int) ?Eai {
    var file = switch (hostsFile()) {
        .file => |file| file,
        .none => return null,
        .failed => return .SYSTEM,
    };
    defer file.close();
    var have_canon = false;
    var wrong_family = false;
    var buf: [512]u8 = undefined;
    while (list.len < list.items.len) {
        const line = file.nextWithoutComment(&buf) orelse break;
        if (!hasHost(line, name)) continue;
        const addr_end = skipTo(line, 0, true);
        switch (resolver.parseLiteral(line[0..addr_end], family)) {
            .address => |address| list.append(address),
            .none => continue,
            .wrong_family, .bad_scope => wrong_family = true,
        }
        if (have_canon) continue;
        // The first name of the line.
        const start = skipTo(line, addr_end, false);
        const end = skipTo(line, start, true);
        if (end - start >= canon.len) continue;
        var first: Canon = undefined;
        setCanon(&first, line[start..end]);
        if (isValidHostname(first[0 .. end - start :0])) {
            have_canon = true;
            canon.* = first;
        }
    }
    return if (list.len == 0 and wrong_family) .NODATA else null;
}

/// Null with an empty list if the name does not exist.
fn askDns(list: *Addresses, canon: *Canon, name: []const u8, family: c_int, conf: *const resolver.Config) ?Eai {
    var questions: [2][dns.max_query]u8 = undefined;
    var answers: [2][4800]u8 = undefined;
    var queries: [2]resolver.Query = undefined;
    var kinds: [2]u8 = undefined;
    var count: usize = 0;
    for ([2]c_int{ AF.INET6, AF.INET }, [2]u8{ dns.RR.A, dns.RR.AAAA }) |other_family, kind| {
        if (family == other_family) continue;
        const question = resolver.makeQuery(&questions[count], 0, name, 1, kind) orelse return null;
        question[3] = 0; // No need for the AD flag.
        // The answers are told apart by the identification.
        if (count != 0 and question[0] == questions[0][0]) question[0] +%= 1;
        queries[count] = .{ .question = question, .buf = &answers[count] };
        kinds[count] = kind;
        count += 1;
    }

    if (!resolver.exchange(queries[0..count], conf)) return .SYSTEM;

    for (queries[0..count]) |*q| {
        if (q.answer_len < 4) return .AGAIN;
        switch (q.buf[3] & 15) {
            0 => {},
            2 => return .AGAIN,
            3 => return null,
            else => return .FAIL,
        }
    }

    var i = count;
    while (i != 0) {
        i -= 1;
        const reply = queries[i].buf[0..@min(queries[i].answer_len, queries[i].buf.len)];
        var it: dns.Answers = .init(reply);
        while (it.next()) |answer| {
            if (answer.kind == dns.RR.CNAME) {
                var alias: Canon = undefined;
                _ = dns.expandName(reply, answer.start, &alias) orelse continue;
                if (isValidHostname(std.mem.sliceTo(@as([*:0]u8, @ptrCast(&alias)), 0))) canon.* = alias;
                continue;
            }
            if (list.len == list.items.len or answer.kind != kinds[i]) continue;
            if (answer.kind == dns.RR.A) {
                if (answer.data.len != 4) break;
                list.append(.init4(answer.data[0..4].*));
            } else {
                if (answer.data.len != 16) break;
                list.append(.init6(answer.data[0..16].*, 0));
            }
        }
    }
    return if (list.len == 0) .NODATA else null;
}

/// Tries the name with each of the domains of `search` in resolv.conf, and then alone.
fn searchDns(list: *Addresses, canon: *Canon, name: []const u8, family: c_int) ?Eai {
    var conf: resolver.Config = undefined;
    if (!conf.load()) return .BADFLAGS; // Not SYSTEM: this is what musl gives.

    // A dot at the end, or enough of them inside, mean a name that is complete.
    var search = conf.search;
    const dots = std.mem.count(u8, name, ".");
    if (dots >= conf.dots or std.mem.endsWith(u8, name, ".")) search = "";

    const base = if (std.mem.endsWith(u8, name, ".")) name[0 .. name.len - 1] else name;
    if (base.len == 0 or base[base.len - 1] == '.') return .NONAME;

    // `canon` is also where the name is made: unless an answer changes it, the name asked for is the canonical one.
    var domains = std.mem.tokenizeAny(u8, search, &std.ascii.whitespace);
    while (domains.next()) |domain| {
        const len = base.len + 1 + domain.len;
        if (len >= canon.len) continue;
        setCanon(canon, base);
        canon[base.len] = '.';
        @memcpy(canon[base.len + 1 ..][0..domain.len], domain);
        canon[len] = 0;
        if (askDns(list, canon, canon[0..len], family, &conf)) |failure| return failure;
        if (list.len != 0) return null;
    }

    setCanon(canon, base);
    return askDns(list, canon, name, family, &conf);
}

/// An entry of the policy table of RFC 6724.
const Policy = struct {
    prefix: []const u8,
    /// Of the last byte of the prefix.
    mask: u8 = 0xff,
    precedence: u8,
    label: u8,

    const table = [_]Policy{
        .{ .prefix = &(@as([15]u8, @splat(0)) ++ [1]u8{1}), .precedence = 50, .label = 0 },
        .{ .prefix = &inet.v4_mapped, .precedence = 35, .label = 4 },
        .{ .prefix = &.{ 0x20, 0x02 }, .precedence = 30, .label = 2 },
        .{ .prefix = &.{ 0x20, 0x01, 0, 0 }, .precedence = 5, .label = 5 },
        .{ .prefix = &.{0xfc}, .mask = 0xfe, .precedence = 3, .label = 13 },
    };
    const other: Policy = .{ .prefix = "", .precedence = 40, .label = 1 };

    fn of(a: *const [16]u8) *const Policy {
        for (&table) |*policy| {
            const last = policy.prefix.len - 1;
            if (std.mem.eql(u8, a[0..last], policy.prefix[0..last]) and a[last] & policy.mask == policy.prefix[last])
                return policy;
        }
        return &other;
    }
};

fn scopeOf(a: *const [16]u8) c_int {
    const loopback = comptime @as([15]u8, @splat(0)) ++ [1]u8{1};
    if (a[0] == 0xff) return a[1] & 15;
    if (inet.isLinkLocal(a)) return 2;
    if (std.mem.eql(u8, a, &loopback)) return 2;
    if (a[0] == 0xfe and a[1] & 0xc0 == 0xc0) return 5;
    return 14;
}

/// The number of bits at the start that are the same.
fn commonPrefix(a: *const [16]u8, b: *const [16]u8) c_int {
    return @clz(std.mem.readInt(u128, a, .big) ^ std.mem.readInt(u128, b, .big));
}

/// A part of the address selection of RFC 6724, without its rules 3, 4 and 7: a key of 31 bits for each address, by
/// which they are sorted. The kernel tells which source address it would use.
fn sortKey(address: *const Address, place: usize) c_int {
    const usable = 0x40000000;
    const matching_scope = 0x20000000;
    const matching_label = 0x10000000;

    var to: SockAddr = .zero;
    var from: SockAddr = .zero;
    var len: socklen_t = undefined;
    if (address.family == AF.INET6) {
        to.in6 = .{ .port = 65535, .addr = address.bytes, .scope_id = address.scope_id };
        len = @sizeOf(SockAddrIn6);
    } else {
        to.in = .{ .port = 65535, .addr = address.bytes[0..4].* };
        len = @sizeOf(SockAddrIn);
    }
    const to_bytes = address.mapped();
    const policy = Policy.of(&to_bytes);
    const scope = scopeOf(&to_bytes);

    var key: c_int = 0;
    const fd = sockets.socket(address.family, SOCK.DGRAM | SOCK.CLOEXEC, IPPROTO_UDP);
    if (fd >= 0) {
        if (sockets.connect(fd, &to.any, len) == 0) {
            key |= usable;
            if (sockets.getsockname(fd, &from.any, &len) == 0) {
                const from_bytes = if (address.family == AF.INET6) from.in6.addr else Address.init4(from.in.addr).mapped();
                if (scope == scopeOf(&from_bytes)) key |= matching_scope;
                if (policy.label == Policy.of(&from_bytes).label) key |= matching_label;
                key |= commonPrefix(&from_bytes, &to_bytes) << 8;
            }
        }
        _ = common.c.close(fd);
    }
    key |= @as(c_int, policy.precedence) << 20;
    key |= (15 - scope) << 16;
    return key | @as(c_int, @intCast(48 - place));
}

fn hasHigherKey(_: void, a: Address, b: Address) bool {
    return a.sort_key > b.sort_key;
}

/// Without a name, the address of this host or of all its interfaces. Null on success, and then the list is not empty.
fn findAddresses(
    list: *Addresses,
    canon: *Canon,
    name_or_null: ?[*:0]const u8,
    wanted_family: c_int,
    wanted_flags: c_int,
) ?Eai {
    canon[0] = 0;

    // IPv6 with mapped IPv4 addresses is like asking for all families, with a change of the results.
    const mapped = wanted_family == AF.INET6 and wanted_flags & AI.V4MAPPED != 0;
    const family: c_int = if (mapped) AF.UNSPEC else wanted_family;

    if (name_or_null) |name_ptr| {
        const len = common.lengthUpTo(name_ptr, 255);
        if (len == 0 or len == 255) return .NONAME;
        const name = name_ptr[0..len];
        setCanon(canon, name);
        switch (resolver.parseLiteral(name, family)) {
            .address => |address| list.append(address),
            .wrong_family => return .NODATA,
            .bad_scope => return .NONAME,
            .none => {
                if (wanted_flags & AI.NUMERICHOST != 0) return .NONAME;
                if (findInHosts(list, canon, name, family)) |failure| return failure;
                if (list.len == 0) if (searchDns(list, canon, name, family)) |failure| return failure;
                if (list.len == 0) return .NONAME;
            },
        }
    } else addAnyOrLoopback(list, family, wanted_flags);

    if (mapped) mapAddresses(list, wanted_flags & AI.ALL != 0);

    // The order matters only if there is more than one, and IPv6 among them.
    if (list.len < 2 or family == AF.INET) return null;
    for (list.slice()) |*address| {
        if (address.family != AF.INET) break;
    } else return null;

    const old_cancel = common.disableCancel();
    for (list.slice(), 0..) |*address, i| address.sort_key = sortKey(address, i);
    std.sort.insertion(Address, list.slice(), {}, hasHigherKey);
    common.restoreCancel(old_cancel);
    return null;
}

/// Turns IPv4 addresses into IPv6 ones, or drops them if there are others and not all are wanted.
fn mapAddresses(list: *Addresses, all: bool) void {
    const has_v6 = for (list.slice()) |*address| {
        if (address.family == AF.INET6) break true;
    } else false;
    if (has_v6 and !all) {
        var kept: usize = 0;
        for (list.slice()) |address| {
            if (address.family != AF.INET6) continue;
            list.items[kept] = address;
            kept += 1;
        }
        list.len = kept;
    }
    for (list.slice()) |*address| {
        address.bytes = address.mapped();
        address.family = AF.INET6;
    }
}

// getaddrinfo

const AddrInfo = extern struct {
    flags: c_int = 0,
    family: c_int,
    kind: c_int,
    proto: c_int,
    addr_len: socklen_t,
    addr: ?*SockAddr,
    canon_name: ?[*:0]u8,
    next: ?*AddrInfo = null,
};

/// All results are one block of memory, of which a program may free parts.
const Entry = extern struct {
    info: AddrInfo,
    addr: SockAddr,
    lock: c_int,
    slot: c_short,
    /// In the first entry: how many are not freed yet.
    refs: c_short,
};

/// Whether the family is configured: a socket for it can be made, and it has a way to the loopback address.
/// Null and `errno` if that cannot be told.
fn isConfigured(family: c_int) ?bool {
    var loopback: SockAddr = .zero;
    var len: socklen_t = undefined;
    if (family == AF.INET) {
        loopback.in = .{ .port = 65535, .addr = .{ 127, 0, 0, 1 } };
        len = @sizeOf(SockAddrIn);
    } else {
        loopback.in6 = .{ .port = 65535 };
        loopback.in6.addr[15] = 1;
        len = @sizeOf(SockAddrIn6);
    }
    const fd = sockets.socket(family, SOCK.CLOEXEC | SOCK.DGRAM, IPPROTO_UDP);
    if (fd >= 0) {
        const old_cancel = common.disableCancel();
        const r = sockets.connect(fd, &loopback.any, len);
        const e = common.getErrno();
        common.restoreCancel(old_cancel);
        _ = common.c.close(fd);
        if (r == 0) return true;
        common.setErrno(e);
    }
    return switch (common.getErrno()) {
        .ADDRNOTAVAIL, .AFNOSUPPORT, .HOSTUNREACH, .NETDOWN, .NETUNREACH => false,
        else => null,
    };
}

fn getaddrinfo(
    noalias host: ?[*:0]const u8,
    noalias service: ?[*:0]const u8,
    noalias hint: ?*const AddrInfo,
    noalias out: *?*AddrInfo,
) callconv(.c) c_int {
    return @backingInt(makeAddrInfo(host, service, hint, out) orelse return 0);
}

fn makeAddrInfo(
    host: ?[*:0]const u8,
    service_or_null: ?[*:0]const u8,
    hint: ?*const AddrInfo,
    out: *?*AddrInfo,
) ?Eai {
    if (host == null and service_or_null == null) return .NONAME;

    var family: c_int = AF.UNSPEC;
    var flags: c_int = 0;
    var proto: c_int = 0;
    var kind: c_int = 0;
    if (hint) |h| {
        family = h.family;
        flags = h.flags;
        proto = h.proto;
        kind = h.kind;
        const known_flags: c_int = AI.PASSIVE | AI.CANONNAME | AI.NUMERICHOST | AI.V4MAPPED | AI.ALL | AI.ADDRCONFIG |
            AI.NUMERICSERV;
        if (flags & ~known_flags != 0) return .BADFLAGS;
        switch (family) {
            AF.INET, AF.INET6, AF.UNSPEC => {},
            else => return .FAMILY,
        }
    }

    var no_family = false;
    if (flags & AI.ADDRCONFIG != 0) {
        for ([2]c_int{ AF.INET, AF.INET6 }, [2]c_int{ AF.INET6, AF.INET }) |tested, other| {
            if (family == other) continue;
            if (isConfigured(tested) orelse return .SYSTEM) continue;
            if (family == tested) no_family = true;
            family = other;
        }
    }

    var services: Services = .{};
    const service_name: ?[]const u8 = if (service_or_null) |s| std.mem.span(s) else null;
    if (findServices(&services, service_name, proto, kind, flags)) |failure| return failure;

    var addresses: Addresses = .{};
    var canon: Canon = undefined;
    if (findAddresses(&addresses, &canon, host, family, flags)) |failure| return failure;
    if (no_family) return .NODATA;

    const count = services.len * addresses.len;
    const canon_len = std.mem.findScalar(u8, &canon, 0).?;
    const memory: [*]u8 = @ptrCast(common.c.calloc(1, count * @sizeOf(Entry) + canon_len + 1) orelse return .MEMORY);
    const entries: [*]Entry = @ptrCast(@alignCast(memory));
    const canon_copy = memory + count * @sizeOf(Entry);
    @memcpy(canon_copy[0..canon_len], canon[0..canon_len]);
    const canon_name: ?[*:0]u8 = if (canon_len == 0) null else canon_copy[0..canon_len :0].ptr;

    var k: usize = 0;
    for (addresses.slice()) |*address| for (services.slice()) |*service| {
        const entry = &entries[k];
        const port = std.mem.nativeToBig(u16, service.port);
        const addr_len: socklen_t = if (address.family == AF.INET) len: {
            entry.addr.in = .{ .port = port, .addr = address.bytes[0..4].* };
            break :len @sizeOf(SockAddrIn);
        } else len: {
            entry.addr.in6 = .{ .port = port, .addr = address.bytes, .scope_id = address.scope_id };
            break :len @sizeOf(SockAddrIn6);
        };
        entry.info = .{
            .family = address.family,
            .kind = service.kind,
            .proto = service.proto,
            .addr_len = addr_len,
            .addr = &entry.addr,
            .canon_name = canon_name,
        };
        entry.slot = @intCast(k);
        if (k != 0) entries[k - 1].info.next = &entry.info;
        k += 1;
    };
    entries[0].refs = @intCast(count);
    out.* = &entries[0].info;
    return null;
}

fn freeaddrinfo(list: *AddrInfo) callconv(.c) void {
    var count: c_short = 1;
    var last = list;
    while (last.next) |next| : (last = next) count += 1;
    const entry: *Entry = @fieldParentPtr("info", last);
    const first: *Entry = @ptrFromInt(@intFromPtr(entry) - @as(usize, @intCast(entry.slot)) * @sizeOf(Entry));
    common.c.__lock(&first.lock);
    first.refs -= count;
    if (first.refs == 0) common.c.free(first) else common.c.__unlock(&first.lock);
}

// getnameinfo

const NI = struct {
    const NUMERICHOST = 0x01;
    const NUMERICSERV = 0x02;
    const NAMEREQD = 0x08;
    const DGRAM = 0x10;
    const NUMERICSCOPE = 0x100;
};

/// The name that has the PTR record of an address.
fn writeReverseName(t: *Text, address: *const Address) void {
    const bytes = address.mapped();
    if (std.mem.startsWith(u8, &bytes, &inet.v4_mapped)) {
        for (0..4) |i| {
            t.number(bytes[15 - i], 10);
            t.char('.');
        }
        t.string("in-addr.arpa");
    } else {
        for (0..16) |i| {
            const byte = bytes[15 - i];
            t.number(byte & 15, 16);
            t.char('.');
            t.number(byte >> 4, 16);
            t.char('.');
        }
        t.string("ip6.arpa");
    }
}

fn nameFromHosts(out: *[256]u8, address: *const Address) ?[:0]u8 {
    var file = switch (hostsFile()) {
        .file => |file| file,
        else => return null,
    };
    defer file.close();
    const wanted = address.mapped();
    var buf: [512]u8 = undefined;
    while (file.nextWithoutComment(&buf)) |line| {
        const addr_end = skipTo(line, 0, true);
        if (addr_end == line.len) continue;
        const found = switch (resolver.parseLiteral(line[0..addr_end], AF.UNSPEC)) {
            .address => |found| found,
            else => continue,
        };
        const bytes = found.mapped();
        if (!std.mem.eql(u8, &bytes, &wanted) or found.scope_id != address.scope_id) continue;

        const start = skipTo(line, addr_end, false);
        const name = line[start..skipTo(line, start, true)];
        if (name.len >= out.len) continue;
        setCanon(out, name);
        return out[0..name.len :0];
    }
    return null;
}

fn nameFromDns(out: *[256]u8, address: *const Address) ?[:0]u8 {
    var name_buf: [80]u8 = undefined;
    var name: Text = .{ .buf = &name_buf };
    writeReverseName(&name, address);
    var question_buf: [dns.max_query]u8 = undefined;
    const question = resolver.makeQuery(&question_buf, 0, name.finish(), 1, dns.RR.PTR) orelse return null;
    question[3] = 0; // No need for the AD flag.
    var buf: [512]u8 = undefined;
    const len = resolver.send(question, &buf) orelse return null;
    const reply = buf[0..@min(len, buf.len)];

    out[0] = 0;
    var it: dns.Answers = .init(reply);
    while (it.next()) |answer| {
        if (answer.kind != dns.RR.PTR) continue;
        if (dns.expandName(reply, answer.start, out) == null) out[0] = 0;
    }
    return std.mem.sliceTo(@as([*:0]u8, @ptrCast(out)), 0);
}

fn numericName(out: *[256]u8, address: *const Address, flags: c_int) [:0]u8 {
    var t: Text = .{ .buf = out };
    if (address.family == AF.INET) {
        inet.write4(&t, address.bytes[0..4]);
    } else {
        t.len = inet.format6(&address.bytes, out[0..inet.text6_len]).len;
    }
    if (address.scope_id != 0) {
        t.char('%');
        const named = flags & NI.NUMERICSCOPE == 0 and
            (inet.isLinkLocal(&address.bytes) or inet.isMulticastLinkLocal(&address.bytes));
        var interface: [interfaces.IF_NAMESIZE]u8 = undefined;
        if (named and interfaces.if_indextoname(address.scope_id, &interface) != null)
            t.string(std.mem.sliceTo(&interface, 0))
        else
            t.number(address.scope_id, 10);
    }
    return t.finish();
}

fn nameFromServices(out: *[256]u8, port: u16, proto: c_int) ?[:0]u8 {
    var file = common.Lines.open("/etc/services") orelse return null;
    defer file.close();
    var buf: [128]u8 = undefined;
    while (file.nextWithoutComment(&buf)) |line| {
        const name_end = skipTo(line, 0, true);
        if (name_end == line.len) continue;
        const service = parseService(line[name_end + 1 ..]) orelse continue;
        if (service.port != port or service.proto != proto or name_end > 31) continue;
        setCanon(out, line[0..name_end]);
        return out[0..name_end :0];
    }
    return null;
}

/// Gives false if there is not enough room.
fn giveText(out: [*]u8, size: socklen_t, text: [:0]const u8) bool {
    if (text.len >= size) return false;
    @memcpy(out[0 .. text.len + 1], text.ptr[0 .. text.len + 1]);
    return true;
}

fn getnameinfo(
    noalias sa: *align(2) const SockAddr,
    sa_len: socklen_t,
    noalias node: ?[*]u8,
    node_len: socklen_t,
    noalias service: ?[*]u8,
    service_len: socklen_t,
    flags: c_int,
) callconv(.c) c_int {
    return @backingInt(findNames(sa, sa_len, node, node_len, service, service_len, flags) orelse return 0);
}

fn findNames(
    sa: *align(2) const SockAddr,
    sa_len: socklen_t,
    node: ?[*]u8,
    node_len: socklen_t,
    service: ?[*]u8,
    service_len: socklen_t,
    flags: c_int,
) ?Eai {
    const address: Address = switch (sa.any.family) {
        AF.INET => if (sa_len < @sizeOf(SockAddrIn)) return .FAMILY else .init4(sa.in.addr),
        AF.INET6 => if (sa_len < @sizeOf(SockAddrIn6)) return .FAMILY else .init6(sa.in6.addr, sa.in6.scope_id),
        else => return .FAMILY,
    };
    var buf: [256]u8 = undefined;

    if (node_len != 0) if (node) |out| {
        const name = name: {
            if (flags & NI.NUMERICHOST == 0) {
                if (nameFromHosts(&buf, &address)) |name| if (name.len != 0) break :name name;
                if (nameFromDns(&buf, &address)) |name| if (name.len != 0) break :name name;
            }
            if (flags & NI.NAMEREQD != 0) return .NONAME;
            break :name numericName(&buf, &address, flags);
        };
        if (!giveText(out, node_len, name)) return .OVERFLOW;
    };

    if (service_len != 0) if (service) |out| {
        // The port is at the same place for both families.
        const port = std.mem.bigToNative(u16, sa.in.port);
        const proto: c_int = if (flags & NI.DGRAM != 0) IPPROTO_UDP else IPPROTO_TCP;
        const name = name: {
            if (flags & NI.NUMERICSERV == 0) {
                if (nameFromServices(&buf, port, proto)) |name| if (name.len != 0) break :name name;
            }
            var t: Text = .{ .buf = &buf };
            t.number(port, 10);
            break :name t.finish();
        };
        if (!giveText(out, service_len, name)) return .OVERFLOW;
    };
    return null;
}

// The older functions for hosts

const HostEnt = extern struct {
    name: ?[*:0]u8,
    aliases: [*]?[*:0]u8,
    family: c_int,
    addr_size: c_int,
    addrs: [*]?[*]u8,
};

/// A piece-wise user of the caller's memory.
const Room = struct {
    rest: []u8,

    /// Null if there is not enough memory.
    fn pointers(room: *Room, comptime P: type, count: usize) ?[*]?P {
        const skip = -%@intFromPtr(room.rest.ptr) & (@alignOf(P) - 1);
        const size = count * @sizeOf(P);
        if (room.rest.len < skip + size) return null;
        const out: [*]?P = @ptrCast(@alignCast(room.rest[skip..].ptr));
        room.rest = room.rest[skip + size ..];
        return out;
    }

    fn bytes(room: *Room, s: []const u8) ?[*]u8 {
        if (room.rest.len < s.len) return null;
        defer room.rest = room.rest[s.len..];
        @memcpy(room.rest[0..s.len], s);
        return room.rest.ptr;
    }

    fn string(room: *Room, s: [:0]const u8) ?[*:0]u8 {
        return @ptrCast(room.bytes(s.ptr[0 .. s.len + 1]) orelse return null);
    }
};

fn setHostErrorTo(err: *c_int, code: HostError, e: E) c_int {
    err.* = @backingInt(code);
    return @backingInt(e);
}

fn gethostbyname2_r(
    name: [*:0]const u8,
    family: c_int,
    h: *HostEnt,
    buf: [*]u8,
    buf_len: usize,
    out: *?*HostEnt,
    err: *c_int,
) callconv(.c) c_int {
    out.* = null;
    var addresses: Addresses = .{};
    var canon_buf: Canon = undefined;
    if (findAddresses(&addresses, &canon_buf, name, family, AI.CANONNAME)) |failure| return switch (failure) {
        .NONAME => setHostErrorTo(err, .host_not_found, .SUCCESS),
        .NODATA => setHostErrorTo(err, .no_data, .SUCCESS),
        .AGAIN => setHostErrorTo(err, .try_again, .AGAIN),
        .SYSTEM => setHostErrorTo(err, .no_recovery, common.getErrno()),
        else => setHostErrorTo(err, .no_recovery, .BADMSG),
    };
    const canon = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&canon_buf)), 0);
    var room: Room = .{ .rest = buf[0..buf_len] };
    fillHostEnt(h, &room, family, addresses.slice(), canon, std.mem.span(name)) orelse return @backingInt(E.RANGE);
    out.* = h;
    return 0;
}

fn fillHostEnt(h: *HostEnt, room: *Room, family: c_int, addresses: []const Address, canon: [:0]const u8, name: [:0]const u8) ?void {
    const size: usize = if (family == AF.INET6) 16 else 4;
    const aliases = room.pointers([*:0]u8, 3) orelse return null;
    const addrs = room.pointers([*]u8, addresses.len + 1) orelse return null;
    for (addresses, 0..) |*address, i| addrs[i] = room.bytes(address.bytes[0..size]) orelse return null;
    addrs[addresses.len] = null;
    aliases[0] = room.string(canon) orelse return null;
    aliases[1] = if (std.mem.eql(u8, canon, name)) null else room.string(name) orelse return null;
    aliases[2] = null;
    h.* = .{ .name = aliases[0], .aliases = aliases, .family = family, .addr_size = @intCast(size), .addrs = addrs };
    return {};
}

fn gethostbyname_r(
    name: [*:0]const u8,
    h: *HostEnt,
    buf: [*]u8,
    buf_len: usize,
    out: *?*HostEnt,
    err: *c_int,
) callconv(.c) c_int {
    return gethostbyname2_r(name, AF.INET, h, buf, buf_len, out, err);
}

fn gethostbyaddr_r(
    addr: [*]const u8,
    len: socklen_t,
    family: c_int,
    h: *HostEnt,
    buf: [*]u8,
    buf_len: usize,
    out: *?*HostEnt,
    err: *c_int,
) callconv(.c) c_int {
    out.* = null;
    var sa: SockAddr = .zero;
    const sa_len: socklen_t = if (family == AF.INET6 and len == 16) len: {
        sa.in6 = .{ .addr = addr[0..16].* };
        break :len @sizeOf(SockAddrIn6);
    } else if (family == AF.INET and len == 4) len: {
        sa.in = .{ .addr = addr[0..4].* };
        break :len @sizeOf(SockAddrIn);
    } else return setHostErrorTo(err, .no_recovery, .INVAL);

    const range: c_int = @backingInt(E.RANGE);
    var room: Room = .{ .rest = buf[0..buf_len] };
    const addrs = room.pointers([*]u8, 2) orelse return range;
    const aliases = room.pointers([*:0]u8, 2) orelse return range;
    addrs[0] = room.bytes(addr[0..len]) orelse return range;
    addrs[1] = null;
    if (room.rest.len == 0) return range;

    const name_len: socklen_t = @intCast(@min(room.rest.len, std.math.maxInt(socklen_t)));
    if (findNames(&sa, sa_len, room.rest.ptr, name_len, null, 0, 0)) |failure| return switch (failure) {
        .AGAIN => setHostErrorTo(err, .try_again, .AGAIN),
        .OVERFLOW => range,
        .SYSTEM => setHostErrorTo(err, .no_recovery, common.getErrno()),
        else => setHostErrorTo(err, .no_recovery, .BADMSG),
    };
    aliases[0] = @ptrCast(room.rest.ptr);
    aliases[1] = null;
    h.* = .{ .name = aliases[0], .aliases = aliases, .family = family, .addr_size = @intCast(len), .addrs = addrs };
    out.* = h;
    return 0;
}

/// The result of a function that has no room from its caller: one block that grows until the result fits.
const HostBlock = struct {
    memory: ?*HostEnt = null,
    size: usize = 0,

    fn grow(block: *HostBlock) ?[]u8 {
        common.c.free(block.memory);
        block.size = if (block.size == 0) 127 else block.size * 2 + 1;
        block.memory = @ptrCast(@alignCast(common.c.malloc(block.size)));
        const h = block.memory orelse {
            errors.setHostError(.no_recovery);
            return null;
        };
        return @as([*]u8, @ptrCast(h))[@sizeOf(HostEnt)..block.size];
    }
};

fn gethostbyname2(name: [*:0]const u8, family: c_int) callconv(.c) ?*HostEnt {
    const static = struct {
        var block: HostBlock = .{};
    };
    static.block.size = 0;
    while (true) {
        const buf = static.block.grow() orelse return null;
        var out: ?*HostEnt = null;
        const e = gethostbyname2_r(name, family, static.block.memory.?, buf.ptr, buf.len, &out, errors.__h_errno_location());
        if (e != @backingInt(E.RANGE)) return out;
    }
}

fn gethostbyname(name: [*:0]const u8) callconv(.c) ?*HostEnt {
    return gethostbyname2(name, AF.INET);
}

fn gethostbyaddr(addr: [*]const u8, len: socklen_t, family: c_int) callconv(.c) ?*HostEnt {
    const static = struct {
        var block: HostBlock = .{};
    };
    static.block.size = 0;
    while (true) {
        const buf = static.block.grow() orelse return null;
        var out: ?*HostEnt = null;
        const e = gethostbyaddr_r(addr, len, family, static.block.memory.?, buf.ptr, buf.len, &out, errors.__h_errno_location());
        if (e != @backingInt(E.RANGE)) return out;
    }
}

// The older functions for services

const ServEnt = extern struct {
    name: [*:0]const u8,
    aliases: [*]?[*:0]const u8,
    /// In network byte order.
    port: c_int,
    proto: [*:0]const u8,
};

/// Zero for null, and null for another protocol.
fn protocolNumber(proto: ?[*:0]const u8) ?c_int {
    const name = std.mem.span(proto orelse return 0);
    if (std.mem.eql(u8, name, "tcp")) return IPPROTO_TCP;
    if (std.mem.eql(u8, name, "udp")) return IPPROTO_UDP;
    return null;
}

fn isNumber(text: []const u8) bool {
    return text.len == 0 or common.parseNumber(text, 10).end == text.len;
}

fn getservbyname_r(
    name: [*:0]const u8,
    proto: ?[*:0]const u8,
    s: *ServEnt,
    buf: [*]u8,
    buf_len: usize,
    out: *?*ServEnt,
) callconv(.c) c_int {
    out.* = null;
    if (isNumber(std.mem.span(name))) return @backingInt(E.NOENT);
    var room: Room = .{ .rest = buf[0..buf_len] };
    const aliases = room.pointers([*:0]const u8, 2) orelse return @backingInt(E.RANGE);
    const proto_number = protocolNumber(proto) orelse return @backingInt(E.INVAL);

    var services: Services = .{};
    if (findServices(&services, std.mem.span(name), proto_number, 0, 0)) |failure| return switch (failure) {
        .MEMORY, .SYSTEM => @backingInt(E.NOMEM),
        else => @backingInt(E.NOENT),
    };
    aliases[0] = name;
    aliases[1] = null;
    const service = &services.items[0];
    s.* = .{
        .name = name,
        .aliases = aliases,
        .port = std.mem.nativeToBig(u16, service.port),
        .proto = if (service.proto == IPPROTO_TCP) "tcp" else "udp",
    };
    out.* = s;
    return 0;
}

fn getservbyname(name: [*:0]const u8, proto: ?[*:0]const u8) callconv(.c) ?*ServEnt {
    const static = struct {
        var entry: ServEnt = undefined;
        var buf: [2]?[*:0]const u8 = undefined;
    };
    var out: ?*ServEnt = null;
    _ = getservbyname_r(name, proto, &static.entry, @ptrCast(&static.buf), @sizeOf(@TypeOf(static.buf)), &out);
    return out;
}

fn getservbyport_r(
    port: c_int,
    proto_or_null: ?[*:0]const u8,
    s: *ServEnt,
    buf: [*]u8,
    buf_len: usize,
    out: *?*ServEnt,
) callconv(.c) c_int {
    const proto = proto_or_null orelse {
        const r = getservbyport_r(port, "tcp", s, buf, buf_len, out);
        return if (r == 0) 0 else getservbyport_r(port, "udp", s, buf, buf_len, out);
    };
    out.* = null;
    var room: Room = .{ .rest = buf[0..buf_len] };
    const aliases = room.pointers([*:0]const u8, 2) orelse return @backingInt(E.RANGE);
    if (room.rest.len == 0) return @backingInt(E.RANGE);
    const proto_number = protocolNumber(proto) orelse return @backingInt(E.INVAL);

    const net_port: u16 = @truncate(@as(c_uint, @bitCast(port)));
    var name_buf: [256]u8 = undefined;
    const host_port = std.mem.bigToNative(u16, net_port);
    const name = nameFromServices(&name_buf, host_port, proto_number) orelse return @backingInt(E.NOENT);
    // A port as text is no name.
    const number = common.parseNumber(name, 10);
    if (name.len == 0 or (number.end != 0 and number.value == host_port)) return @backingInt(E.NOENT);

    const copy = room.string(name) orelse return @backingInt(E.RANGE);
    aliases[0] = copy;
    aliases[1] = null;
    s.* = .{ .name = copy, .aliases = aliases, .port = port, .proto = proto };
    out.* = s;
    return 0;
}

fn getservbyport(port: c_int, proto: ?[*:0]const u8) callconv(.c) ?*ServEnt {
    const static = struct {
        var entry: ServEnt = undefined;
        var buf: [32]u8 align(@alignOf(usize)) = undefined;
    };
    var out: ?*ServEnt = null;
    _ = getservbyport_r(port, proto, &static.entry, &static.buf, static.buf.len, &out);
    return out;
}

test "lines of /etc/services and /etc/hosts" {
    try std.testing.expectEqual(Service.tcp(80), parseService("\t\t80/tcp www\n").?);
    try std.testing.expectEqual(Service.udp(53), parseService(" 53/udp\n").?);
    try std.testing.expectEqual(null, parseService(" 70000/tcp\n"));
    try std.testing.expectEqual(null, parseService(" 5/sctp\n"));
    try std.testing.expect(hasWord("http 80/tcp www web", "web"));
    try std.testing.expect(hasWord("http 80/tcp www web", "http"));
    try std.testing.expect(!hasWord("https 443/tcp\n", "http"));
    try std.testing.expect(hasHost("127.0.0.1 xa a\n", "a"));
    try std.testing.expect(!hasHost("127.0.0.1 a", "a"));
    try std.testing.expect(!hasHost("a b\n", "a"));
}

test writeReverseName {
    var buf: [80]u8 = undefined;
    var t: Text = .{ .buf = &buf };
    writeReverseName(&t, &Address.init4(.{ 192, 0, 2, 1 }));
    try std.testing.expectEqualStrings("1.2.0.192.in-addr.arpa", t.finish());
    t.len = 0;
    writeReverseName(&t, &Address.init6(inet.parse6("2001:db8::567:89ab").?, 0));
    try std.testing.expectEqualStrings(
        "b.a.9.8.7.6.5.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.8.b.d.0.1.0.0.2.ip6.arpa",
        t.finish(),
    );
}

test "address selection" {
    const loopback = inet.parse6("::1").?;
    const global = inet.parse6("2001:db8::1").?;
    const teredo = inet.parse6("2001::1").?;
    const local = inet.parse6("fe80::1").?;
    try std.testing.expectEqual(50, Policy.of(&loopback).precedence);
    try std.testing.expectEqual(40, Policy.of(&global).precedence);
    try std.testing.expectEqual(5, Policy.of(&teredo).precedence);
    try std.testing.expectEqual(35, Policy.of(&Address.init4(.{ 192, 0, 2, 1 }).mapped()).precedence);
    try std.testing.expectEqual(13, Policy.of(&inet.parse6("fd00::1").?).label);
    try std.testing.expectEqual(2, scopeOf(&loopback));
    try std.testing.expectEqual(2, scopeOf(&local));
    try std.testing.expectEqual(14, scopeOf(&global));
    try std.testing.expectEqual(20, commonPrefix(&global, &teredo));
}
