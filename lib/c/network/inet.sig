//! Byte order, addresses as text, Ethernet addresses and the protocol table.

const builtin = @import("builtin");
const std = @import("std");

const common = @import("common.sig");
const symbol = common.symbol;
const AF = common.AF;
const In6Addr = common.In6Addr;
const InAddr = common.InAddr;
const Text = common.Text;
const socklen_t = common.socklen_t;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&swap32, "htonl");
        symbol(&swap32, "ntohl");
        symbol(&swap16, "htons");
        symbol(&swap16, "ntohs");

        symbol(&in6addr_any, "in6addr_any");
        symbol(&in6addr_loopback, "in6addr_loopback");

        symbol(&inet_addr, "inet_addr");
        symbol(&inet_aton, "inet_aton");
        symbol(&inet_aton, "__inet_aton");
        symbol(&inet_network, "inet_network");
        symbol(&inet_makeaddr, "inet_makeaddr");
        symbol(&inet_lnaof, "inet_lnaof");
        symbol(&inet_netof, "inet_netof");
        symbol(&inet_ntoa, "inet_ntoa");
        symbol(&inet_ntop, "inet_ntop");
        symbol(&inet_pton, "inet_pton");

        symbol(&ether_aton, "ether_aton");
        symbol(&ether_aton_r, "ether_aton_r");
        symbol(&ether_ntoa, "ether_ntoa");
        symbol(&ether_ntoa_r, "ether_ntoa_r");
        symbol(&ether_line, "ether_line");
        symbol(&ether_ntohost, "ether_ntohost");
        symbol(&ether_hostton, "ether_hostton");

        symbol(&endprotoent, "endprotoent");
        symbol(&setprotoent, "setprotoent");
        symbol(&getprotoent, "getprotoent");
        symbol(&getprotobyname, "getprotobyname");
        symbol(&getprotobynumber, "getprotobynumber");

        // There are no databases of hosts, networks and services that could be walked through.
        symbol(&setNothing, "sethostent");
        symbol(&setNothing, "setnetent");
        symbol(&setNothing, "setservent");
        symbol(&endNothing, "endhostent");
        symbol(&endNothing, "endnetent");
        symbol(&endNothing, "endservent");
        symbol(&getNothing, "gethostent");
        symbol(&getNothing, "getnetent");
        symbol(&getNothing, "getservent");
        symbol(&getnetbyaddr, "getnetbyaddr");
        symbol(&getnetbyname, "getnetbyname");
    }
}

fn swap32(x: u32) callconv(.c) u32 {
    return std.mem.nativeToBig(u32, x);
}

fn swap16(x: u16) callconv(.c) u16 {
    return std.mem.nativeToBig(u16, x);
}

const in6addr_any: In6Addr = .{};
const in6addr_loopback: In6Addr = .{ .bytes = @as([15]u8, @splat(0)) ++ [1]u8{1} };

/// The start of an IPv4 address that is mapped into IPv6.
pub const v4_mapped = [12]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };

pub fn isLinkLocal(a: *const [16]u8) bool {
    return a[0] == 0xfe and a[1] & 0xc0 == 0x80;
}

pub fn isMulticastLinkLocal(a: *const [16]u8) bool {
    return a[0] == 0xff and a[1] & 0xf == 2;
}

// IPv4

/// `inet_aton`: one to four numbers in any base, where the last one fills the rest of the address.
pub fn parseLoose4(text: []const u8) ?[4]u8 {
    var parts: [4]c_ulong = @splat(0);
    var s = text;
    const last = for (0..4) |i| {
        if (s.len == 0 or !std.ascii.isDigit(s[0])) return null;
        const number = common.parseNumber(s, 0);
        parts[i] = number.value;
        if (number.end == s.len) break i;
        if (s[number.end] != '.') return null;
        s = s[number.end + 1 ..];
    } else return null;

    for (last..3) |i| {
        const shift: std.math.Log2Int(c_ulong) = @intCast(8 * (3 - i));
        parts[i + 1] = parts[i] & ((@as(c_ulong, 1) << shift) - 1);
        parts[i] >>= shift;
    }
    var out: [4]u8 = undefined;
    for (&out, parts) |*byte, part| byte.* = std.math.cast(u8, part) orelse return null;
    return out;
}

/// `inet_pton`: four decimal numbers without leading zeros.
fn parse4(text: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var pos: usize = 0;
    for (&out, 0..) |*byte, i| {
        var value: u32 = 0;
        var n: usize = 0;
        while (n < 3 and std.ascii.isDigit(at(text, pos + n))) : (n += 1) value = 10 * value + (text[pos + n] - '0');
        if (n == 0 or (n > 1 and text[pos] == '0') or value > 255) return null;
        byte.* = @intCast(value);
        const end: u8 = if (i == 3) 0 else '.';
        if (at(text, pos + n) != end) return null;
        pos += n + 1;
    }
    return out;
}

/// The character at `i`, or zero after the end.
fn at(text: []const u8, i: usize) u8 {
    return if (i < text.len) text[i] else 0;
}

pub fn write4(t: *Text, a: *const [4]u8) void {
    for (a, 0..) |byte, i| {
        if (i != 0) t.char('.');
        t.number(byte, 10);
    }
}

fn inet_aton(text: [*:0]const u8, out: *align(1) [4]u8) callconv(.c) c_int {
    out.* = parseLoose4(std.mem.span(text)) orelse return 0;
    return 1;
}

fn inet_addr(text: [*:0]const u8) callconv(.c) u32 {
    return @bitCast(parseLoose4(std.mem.span(text)) orelse return 0xffffffff);
}

fn inet_network(text: [*:0]const u8) callconv(.c) u32 {
    return swap32(inet_addr(text));
}

fn inet_makeaddr(net: u32, host: u32) callconv(.c) InAddr {
    const high = if (net < 256) net << 24 else if (net < 65536) net << 16 else net << 8;
    return .{ .addr = host | high };
}

fn classShift(addr: u32) u5 {
    return switch (addr >> 24) {
        0...127 => 24,
        128...191 => 16,
        else => 8,
    };
}

fn inet_lnaof(in: InAddr) callconv(.c) u32 {
    return in.addr & ((@as(u32, 1) << classShift(in.addr)) - 1);
}

fn inet_netof(in: InAddr) callconv(.c) u32 {
    return in.addr >> classShift(in.addr);
}

fn inet_ntoa(in: InAddr) callconv(.c) [*:0]u8 {
    const static = struct {
        var buf: [16]u8 = undefined;
    };
    const bytes = std.mem.toBytes(in.addr);
    var t: Text = .{ .buf = &static.buf };
    write4(&t, &bytes);
    return t.finish().ptr;
}

// IPv6

/// `inet_pton` for AF_INET6.
pub fn parse6(text: []const u8) ?[16]u8 {
    var ip: [8]u16 = undefined;
    var gap: ?usize = null;
    var tail4: ?[4]u8 = null;
    var s: usize = 0;
    if (at(text, 0) == ':') {
        if (at(text, 1) != ':') return null;
        s = 1;
    }

    var i: usize = 0;
    while (true) : (i += 1) {
        if (at(text, s) == ':' and gap == null) {
            gap = i;
            ip[i] = 0;
            s += 1;
            if (at(text, s) == 0) break;
            if (i == 7) return null;
            continue;
        }
        var value: u16 = 0;
        var n: usize = 0;
        while (n < 4) : (n += 1) value = value *% 16 +% (common.digit(at(text, s + n), 16) orelse break);
        if (n == 0) return null;
        ip[i] = value;
        const after = at(text, s + n);
        if (after == 0 and (gap != null or i == 7)) break;
        if (i == 7) return null;
        if (after != ':') {
            if (after != '.' or (i < 6 and gap == null)) return null;
            tail4 = parse4(text[s..]) orelse return null;
            i += 1;
            ip[i] = 0;
            break;
        }
        s += n + 1;
    }

    if (gap) |g| {
        const count = i + 1 - g;
        @memmove(ip[8 - count ..], ip[g..][0..count]);
        @memset(ip[g .. 8 - count], 0);
    }
    var out: [16]u8 = undefined;
    for (ip, 0..) |part, k| std.mem.writeInt(u16, out[2 * k ..][0..2], part, .big);
    if (tail4) |a| out[12..16].* = a;
    return out;
}

pub const text6_len = 46;

/// `inet_ntop` for AF_INET6.
pub fn format6(a: *const [16]u8, out: *[text6_len]u8) [:0]u8 {
    var t: Text = .{ .buf = out };
    const mapped = std.mem.eql(u8, a[0..12], &v4_mapped);
    for (0..@as(usize, if (mapped) 6 else 8)) |i| {
        if (i != 0) t.char(':');
        t.number(std.mem.readInt(u16, a[2 * i ..][0..2], .big), 16);
    }
    if (mapped) {
        t.char(':');
        write4(&t, a[12..16]);
    }

    // Replace the longest /(^0|:)[:0]{2,}/ with "::".
    const text = t.buf[0..t.len];
    var best: usize = 0;
    var longest: usize = 2;
    for (text, 0..) |ch, i| {
        if (i != 0 and ch != ':') continue;
        const end = std.mem.findNonePos(u8, text, i, ":0") orelse text.len;
        if (end - i > longest) {
            best = i;
            longest = end - i;
        }
    }
    if (longest > 3) {
        const rest = text[best + longest ..];
        text[best..][0..2].* = "::".*;
        @memmove(text[best + 2 ..][0..rest.len], rest);
        t.len = best + 2 + rest.len;
    }
    return t.finish();
}

fn inet_pton(af: c_int, noalias text: [*:0]const u8, noalias out: [*]u8) callconv(.c) c_int {
    switch (af) {
        AF.INET => out[0..4].* = parse4(std.mem.span(text)) orelse return 0,
        AF.INET6 => out[0..16].* = parse6(std.mem.span(text)) orelse return 0,
        else => {
            common.setErrno(.AFNOSUPPORT);
            return -1;
        },
    }
    return 1;
}

fn inet_ntop(af: c_int, noalias addr: [*]const u8, noalias out: [*]u8, size: socklen_t) callconv(.c) ?[*:0]const u8 {
    var buf: [text6_len]u8 = undefined;
    const text = switch (af) {
        AF.INET => text: {
            var t: Text = .{ .buf = &buf };
            write4(&t, addr[0..4]);
            break :text t.finish();
        },
        AF.INET6 => format6(addr[0..16], &buf),
        else => {
            common.setErrno(.AFNOSUPPORT);
            return null;
        },
    };
    if (text.len >= size) {
        common.setErrno(.NOSPC);
        return null;
    }
    @memcpy(out[0 .. text.len + 1], text.ptr[0 .. text.len + 1]);
    return out[0..text.len :0].ptr;
}

// Ethernet

const EtherAddr = extern struct {
    bytes: [6]u8,
};

fn parseEther(text: []const u8) ?EtherAddr {
    var out: EtherAddr = undefined;
    var s = text;
    for (&out.bytes, 0..) |*byte, i| {
        if (i != 0) {
            if (at(s, 0) != ':') return null;
            s = s[1..];
        }
        const number = common.parseNumber(s, 16);
        byte.* = std.math.cast(u8, number.value) orelse return null;
        s = s[number.end..];
    }
    return if (s.len == 0) out else null;
}

fn ether_aton_r(text: [*:0]const u8, out: *EtherAddr) callconv(.c) ?*EtherAddr {
    out.* = parseEther(std.mem.span(text)) orelse return null;
    return out;
}

fn ether_aton(text: [*:0]const u8) callconv(.c) ?*EtherAddr {
    const static = struct {
        var addr: EtherAddr = undefined;
    };
    return ether_aton_r(text, &static.addr);
}

fn ether_ntoa_r(addr: *const EtherAddr, out: [*]u8) callconv(.c) [*:0]u8 {
    for (addr.bytes, 0..) |byte, i| {
        const hex = "0123456789ABCDEF";
        out[3 * i ..][0..3].* = .{ hex[byte >> 4], hex[byte & 15], ':' };
    }
    out[17] = 0;
    return out[0..17 :0].ptr;
}

fn ether_ntoa(addr: *const EtherAddr) callconv(.c) [*:0]u8 {
    const static = struct {
        var buf: [18]u8 = undefined;
    };
    return ether_ntoa_r(addr, &static.buf);
}

// There is no /etc/ethers.

fn ether_line(line: [*:0]const u8, addr: *EtherAddr, hostname: [*]u8) callconv(.c) c_int {
    _ = .{ line, addr, hostname };
    return -1;
}

fn ether_ntohost(hostname: [*]u8, addr: *const EtherAddr) callconv(.c) c_int {
    _ = .{ hostname, addr };
    return -1;
}

fn ether_hostton(hostname: [*:0]const u8, addr: *EtherAddr) callconv(.c) c_int {
    _ = .{ hostname, addr };
    return -1;
}

// Databases

const ProtoEnt = extern struct {
    name: [*:0]const u8,
    aliases: *const ?[*:0]const u8,
    proto: c_int,
};

const Protocol = struct { c_int, [*:0]const u8 };

const protocols = [_]Protocol{
    .{ 0, "ip" },
    .{ 1, "icmp" },
    .{ 2, "igmp" },
    .{ 3, "ggp" },
    .{ 4, "ipencap" },
    .{ 5, "st" },
    .{ 6, "tcp" },
    .{ 8, "egp" },
    .{ 12, "pup" },
    .{ 17, "udp" },
    .{ 20, "hmp" },
    .{ 22, "xns-idp" },
    .{ 27, "rdp" },
    .{ 29, "iso-tp4" },
    .{ 36, "xtp" },
    .{ 37, "ddp" },
    .{ 38, "idpr-cmtp" },
    .{ 41, "ipv6" },
    .{ 43, "ipv6-route" },
    .{ 44, "ipv6-frag" },
    .{ 45, "idrp" },
    .{ 46, "rsvp" },
    .{ 47, "gre" },
    .{ 50, "esp" },
    .{ 51, "ah" },
    .{ 57, "skip" },
    .{ 58, "ipv6-icmp" },
    .{ 59, "ipv6-nonxt" },
    .{ 60, "ipv6-opts" },
    .{ 73, "rspf" },
    .{ 81, "vmtp" },
    .{ 89, "ospf" },
    .{ 94, "ipip" },
    .{ 98, "encap" },
    .{ 103, "pim" },
    .{ 255, "raw" },
};

var next_protocol: usize = 0;
var protocol_entry: ProtoEnt = undefined;
const no_aliases: ?[*:0]const u8 = null;

fn endprotoent() callconv(.c) void {
    next_protocol = 0;
}

fn setprotoent(stay_open: c_int) callconv(.c) void {
    _ = stay_open;
    next_protocol = 0;
}

fn getprotoent() callconv(.c) ?*ProtoEnt {
    if (next_protocol >= protocols.len) return null;
    const number, const name = protocols[next_protocol];
    next_protocol += 1;
    protocol_entry = .{ .name = name, .aliases = &no_aliases, .proto = number };
    return &protocol_entry;
}

fn getprotobyname(name: [*:0]const u8) callconv(.c) ?*ProtoEnt {
    endprotoent();
    while (getprotoent()) |entry| {
        if (std.mem.eql(u8, std.mem.span(name), std.mem.span(entry.name))) return entry;
    }
    return null;
}

fn getprotobynumber(number: c_int) callconv(.c) ?*ProtoEnt {
    endprotoent();
    while (getprotoent()) |entry| {
        if (entry.proto == number) return entry;
    }
    return null;
}

fn setNothing(stay_open: c_int) callconv(.c) void {
    _ = stay_open;
}

fn endNothing() callconv(.c) void {}

fn getNothing() callconv(.c) ?*anyopaque {
    return null;
}

fn getnetbyaddr(net: u32, kind: c_int) callconv(.c) ?*anyopaque {
    _ = .{ net, kind };
    return null;
}

fn getnetbyname(name: [*:0]const u8) callconv(.c) ?*anyopaque {
    _ = name;
    return null;
}

test parseLoose4 {
    const expectEqual = std.testing.expectEqual;
    try expectEqual([4]u8{ 1, 2, 3, 4 }, parseLoose4("1.2.3.4").?);
    try expectEqual([4]u8{ 1, 2, 0, 3 }, parseLoose4("1.2.3").?);
    try expectEqual([4]u8{ 127, 0, 0, 1 }, parseLoose4("127.1").?);
    try expectEqual([4]u8{ 127, 0, 0, 1 }, parseLoose4("2130706433").?);
    try expectEqual([4]u8{ 255, 8, 16, 1 }, parseLoose4("0xff.010.020.1").?);
    try expectEqual(null, parseLoose4("1.2.3.4.5"));
    try expectEqual(null, parseLoose4("1.2.3.256"));
    try expectEqual(null, parseLoose4("1.2.65536"));
    try expectEqual(null, parseLoose4("1.2.3.4 "));
    try expectEqual(null, parseLoose4("1..3"));
    try expectEqual(null, parseLoose4("-1"));
    try expectEqual(null, parseLoose4(""));
}

test parse4 {
    try std.testing.expectEqual([4]u8{ 192, 0, 2, 255 }, parse4("192.0.2.255").?);
    for ([_][]const u8{ "", "1.2.3", "1.2.3.", "1.2.3.4.", "01.2.3.4", "1.2.3.256", "1.2.3.1000" }) |bad|
        try std.testing.expectEqual(null, parse4(bad));
}

test "IPv6 text" {
    // Text, and the same address as RFC 5952 (but for the longest run of zeros, as musl) writes it.
    const good = [_][2][]const u8{
        .{ "::", "::" },
        .{ "::1", "::1" },
        .{ "1::", "1::" },
        .{ "2001:DB8:0:0:8:800:200C:417A", "2001:db8::8:800:200c:417a" },
        .{ "ff01::101", "ff01::101" },
        .{ "1:0:0:2:0:0:0:3", "1:0:0:2::3" },
        .{ "1:2:3:4:5:6:7::", "1:2:3:4:5:6:7:0" },
        .{ "::2:3:4:5:6:7:8", "0:2:3:4:5:6:7:8" },
        .{ "::ffff:192.0.2.1", "::ffff:192.0.2.1" },
        .{ "1:2:3:4:5:6:1.2.3.4", "1:2:3:4:5:6:102:304" },
    };
    var buf: [text6_len]u8 = undefined;
    for (good) |pair| {
        const addr = parse6(pair[0]) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(pair[1], format6(&addr, &buf));
    }
    for ([_][]const u8{ "", ":", ":1", "1:2", "1::2::3", "1:2:3:4:5:6:7:8:9", "12345::", "1:2:3:4:5:6:7:8::", "::1.2.3", "1.2.3.4", "1:2:3:4:5:6:7:1.2.3.4", "g::" }) |bad|
        try std.testing.expectEqual(null, parse6(bad));
}

test parseEther {
    try std.testing.expectEqual(EtherAddr{ .bytes = .{ 0, 0x1a, 0x2b, 3, 0xff, 0xC } }, parseEther("0:1a:2B:03:ff:c").?);
    for ([_][]const u8{ "", "1:2:3:4:5", "1:2:3:4:5:100", "1:2:3:4:5:6:7", "1-2-3-4-5-6" }) |bad|
        try std.testing.expectEqual(null, parseEther(bad));
    var buf: [18]u8 = undefined;
    const addr: EtherAddr = .{ .bytes = .{ 0, 0x1a, 0x2b, 3, 0xff, 0xC } };
    try std.testing.expectEqualStrings("00:1A:2B:03:FF:0C", std.mem.span(ether_ntoa_r(&addr, &buf)));
}

test "protocols" {
    const tcp = getprotobyname("tcp").?;
    try std.testing.expectEqual(6, tcp.proto);
    try std.testing.expectEqual(null, tcp.aliases.*);
    try std.testing.expectEqualStrings("ospf", std.mem.span(getprotobynumber(89).?.name));
    try std.testing.expectEqual(null, getprotobynumber(254));
}

test "address classes" {
    const made = inet_makeaddr(10, 5);
    try std.testing.expectEqual(0x0a000005, made.addr);
    try std.testing.expectEqual(5, inet_lnaof(made));
    try std.testing.expectEqual(10, inet_netof(made));
    try std.testing.expectEqual(0xc0a801, inet_netof(.{ .addr = 0xc0a80107 }));
}
