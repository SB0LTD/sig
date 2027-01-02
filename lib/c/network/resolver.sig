//! Questions to DNS servers: /etc/resolv.conf, sending and receiving, and the functions of `resolv.h`.

const builtin = @import("builtin");
const std = @import("std");
const linux = std.os.linux;

const common = @import("common.sig");
const dns = @import("dns.sig");
const errors = @import("errors.sig");
const inet = @import("inet.sig");
const interfaces = @import("interfaces.sig");
const sockets = @import("socket.sig");
const symbol = common.symbol;
const AF = common.AF;
const MSG = common.MSG;
const SOCK = common.SOCK;
const SockAddr = common.SockAddr;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&res_init, "res_init");
        symbol(&res_mkquery, "res_mkquery");
        symbol(&res_mkquery, "__res_mkquery");
        symbol(&res_query, "res_query");
        symbol(&res_query, "res_search");
        symbol(&res_querydomain, "res_querydomain");
        symbol(&res_send, "res_send");
        symbol(&res_send, "__res_send");
        symbol(&__res_state, "__res_state");
    }
}

pub const Address = struct {
    /// AF_INET, with four bytes in `bytes`, or AF_INET6.
    family: c_int,
    scope_id: u32 = 0,
    bytes: [16]u8 = @splat(0),
    sort_key: c_int = 0,

    pub fn init4(a: [4]u8) Address {
        return .{ .family = AF.INET, .bytes = a ++ @as([12]u8, @splat(0)) };
    }

    pub fn init6(a: [16]u8, scope_id: u32) Address {
        return .{ .family = AF.INET6, .bytes = a, .scope_id = scope_id };
    }

    /// As an IPv6 address.
    pub fn mapped(a: *const Address) [16]u8 {
        return if (a.family == AF.INET) inet.v4_mapped ++ a.bytes[0..4].* else a.bytes;
    }
};

pub const Literal = union(enum) {
    address: Address,
    /// The text is not an address.
    none,
    wrong_family,
    bad_scope,
};

/// Reads an IPv4 address, or an IPv6 address with an interface after '%'.
pub fn parseLiteral(text: []const u8, family: c_int) Literal {
    if (inet.parseLoose4(text)) |a| {
        return if (family == AF.INET6) .wrong_family else .{ .address = .init4(a) };
    }

    const percent = std.mem.findScalar(u8, text, '%');
    const a = inet.parse6(text[0 .. percent orelse text.len]) orelse return .none;
    if (family == AF.INET) return .wrong_family;
    const scope = if (percent) |i| text[i + 1 ..] else return .{ .address = .init6(a, 0) };

    const number = if (scope.len != 0 and std.ascii.isDigit(scope[0])) common.parseNumber(scope, 10) else common.Number{ .value = 0, .end = 0 };
    if (number.end != 0 and number.end == scope.len) {
        // ULONG_MAX is what a number too large gives; with 32 bits it is a number too.
        if (number.value > std.math.maxInt(u32) or (number.value == std.math.maxInt(c_ulong) and !isMaxU32(scope))) return .bad_scope;
        return .{ .address = .init6(a, @intCast(number.value)) };
    }
    if (!inet.isLinkLocal(&a) and !inet.isMulticastLinkLocal(&a)) return .bad_scope;
    const index = interfaces.indexOfName(scope);
    return if (index == 0) .bad_scope else .{ .address = .init6(a, index) };
}

fn isMaxU32(digits: []const u8) bool {
    return std.mem.eql(u8, std.mem.trimStart(u8, digits, "0"), "4294967295");
}

// /etc/resolv.conf

const max_servers = 3;

pub const Config = struct {
    servers: [max_servers]Address = undefined,
    server_count: usize = 0,
    dots: usize = 1,
    /// In seconds.
    timeout: u32 = 5,
    attempts: u32 = 2,
    search_buf: [256]u8 = undefined,
    search: []const u8 = "",

    /// False and `errno` if the file is there but cannot be read.
    pub fn load(conf: *Config) bool {
        conf.* = .{};
        if (common.Lines.open("/etc/resolv.conf")) |file| {
            var lines = file;
            defer lines.close();
            conf.read(&lines);
        } else switch (common.getErrno()) {
            .NOENT, .NOTDIR, .ACCES => {},
            else => return false,
        }
        if (conf.server_count == 0) {
            conf.servers[0] = .init4(.{ 127, 0, 0, 1 });
            conf.server_count = 1;
        }
        return true;
    }

    fn read(conf: *Config, lines: *common.Lines) void {
        var buf: [256]u8 = undefined;
        while (lines.next(&buf)) |line| {
            if (std.mem.findScalar(u8, line, '\n') == null and !lines.at_end) {
                // Ignore lines that are too long instead of misreading them.
                while (lines.getc()) |ch| if (ch == '\n') break;
                continue;
            }
            conf.parseLine(line);
        }
    }

    fn parseLine(conf: *Config, line: []const u8) void {
        if (argument(line, "options")) |options| {
            if (option(options, "ndots:")) |x| conf.dots = @min(x, 15);
            if (option(options, "attempts:")) |x| conf.attempts = @min(x, 10);
            if (option(options, "timeout:")) |x| conf.timeout = @min(x, 60);
        } else if (argument(line, "nameserver")) |rest| {
            if (conf.server_count == max_servers) return;
            const start = common.skipTo(rest, 0, false);
            const text = rest[start..common.skipTo(rest, start, true)];
            switch (parseLiteral(text, AF.UNSPEC)) {
                .address => |address| {
                    conf.servers[conf.server_count] = address;
                    conf.server_count += 1;
                },
                else => {},
            }
        } else if (argument(line, "domain") orelse argument(line, "search")) |rest| {
            const list = rest[common.skipTo(rest, 0, false)..];
            @memcpy(conf.search_buf[0..list.len], list);
            conf.search = conf.search_buf[0..list.len];
        }
    }

    fn argument(line: []const u8, keyword: []const u8) ?[]const u8 {
        if (!std.mem.startsWith(u8, line, keyword)) return null;
        const rest = line[keyword.len..];
        return if (rest.len != 0 and common.isSpace(rest[0])) rest[1..] else null;
    }

    fn option(options: []const u8, name: []const u8) ?c_ulong {
        const i = std.mem.find(u8, options, name) orelse return null;
        const value = options[i + name.len ..];
        if (value.len == 0 or !std.ascii.isDigit(value[0])) return null;
        return common.parseNumber(value, 10).value;
    }
};

// Sending

pub const Query = struct {
    question: []const u8,
    /// At least 512 bytes.
    buf: []u8,
    /// Zero for no answer. More than `buf.len` if the answer did not fit.
    answer_len: usize = 0,
    /// The answer was cut off, so that it has to come over TCP.
    tcp: bool = false,
    /// What was sent or received over TCP, with the length of two bytes before the message.
    tcp_pos: usize = 0,
    tcp_len: [2]u8 = undefined,

    fn done(q: *const Query) bool {
        return q.answer_len != 0;
    }

    /// The question with its length before it.
    fn tcpQuestion(q: *const Query, prefix: *const [2]u8, skip: usize) Parts {
        return .init(@constCast(prefix), @constCast(q.question), skip);
    }
};

/// Two buffers as one, without the first `skip` bytes.
const Parts = struct {
    iov: [2]common.Iovec,

    fn init(a: []u8, b: []u8, skip: usize) Parts {
        const in_a = @min(skip, a.len);
        const in_b = @min(skip - in_a, b.len);
        return .{ .iov = .{
            .{ .base = a[in_a..].ptr, .len = a.len - in_a },
            .{ .base = b[in_b..].ptr, .len = b.len - in_b },
        } };
    }

    fn message(parts: *Parts) common.MsgHdr {
        return .{ .iov = &parts.iov, .iovlen = parts.iov.len };
    }
};

fn lengthPrefix(question: []const u8) [2]u8 {
    return .{ @truncate(question.len >> 8), @truncate(question.len) };
}

const POLLIN = 1;
const POLLOUT = 4;
const max_queries = 2;
/// Those of TCP connections, then the one for UDP, then the end: -2.
const PollFds = [max_queries + 2]common.PollFd;

fn closeAll(arg: ?*anyopaque) callconv(.c) void {
    const fds: *PollFds = @ptrCast(@alignCast(arg.?));
    for (fds) |pfd| {
        if (pfd.fd < -1) break;
        if (pfd.fd >= 0) _ = linux.close(pfd.fd);
    }
}

fn milliseconds() c_ulong {
    var ts: common.Timespec = undefined;
    if (common.clockGettime(common.CLOCK_MONOTONIC, &ts) < 0 and common.getErrno() == .NOSYS)
        _ = common.clockGettime(common.CLOCK_REALTIME, &ts);
    const ms = ts.sec *% 1000 +% @divTrunc(ts.nsec, 1_000_000);
    return @truncate(@as(u64, @bitCast(ms)));
}

/// Connects and sends what goes at once. Gives the number of bytes sent.
fn startTcp(pfd: *common.PollFd, family: c_int, server: *SockAddr, server_len: u32, q: *const Query) ?usize {
    const TCP_FASTOPEN_CONNECT = 30;
    const fd = sockets.socket(family, SOCK.STREAM | SOCK.CLOEXEC | SOCK.NONBLOCK, 0);
    pfd.fd = fd;
    pfd.events = POLLOUT;
    const on: c_int = 1;
    if (sockets.setsockopt(fd, common.IPPROTO_TCP, TCP_FASTOPEN_CONNECT, &on, @sizeOf(c_int)) == 0) {
        const prefix = lengthPrefix(q.question);
        var parts = q.tcpQuestion(&prefix, 0);
        var msg = parts.message();
        msg.name = server;
        msg.namelen = server_len;
        const r = sockets.sendmsg(fd, &msg, MSG.FASTOPEN | MSG.NOSIGNAL);
        if (r >= 0) {
            if (r == q.question.len + 2) pfd.events = POLLIN;
            return @intCast(r);
        }
        if (common.getErrno() == .INPROGRESS) return 0;
    }
    if (sockets.connect(fd, &server.any, server_len) == 0 or common.getErrno() == .INPROGRESS) return 0;
    _ = common.c.close(fd);
    pfd.fd = -1;
    return null;
}

/// Sends up to two questions to all servers and waits for answers. False and `errno` if there is no socket; that
/// there is no answer is no error.
pub fn exchange(queries: []Query, conf: *const Config) bool {
    const old_cancel = common.disableCancel();
    const server_count = conf.server_count;
    var servers: [max_servers]SockAddr = @splat(.zero);
    var family: c_int = AF.INET;
    for (servers[0..server_count], conf.servers[0..server_count]) |*server, *address| {
        if (address.family == AF.INET) {
            server.in = .{ .port = std.mem.nativeToBig(u16, 53), .addr = address.bytes[0..4].* };
        } else {
            family = AF.INET6;
            server.in6 = .{ .port = std.mem.nativeToBig(u16, 53), .addr = address.bytes, .scope_id = address.scope_id };
        }
    }

    const udp_kind = SOCK.DGRAM | SOCK.CLOEXEC | SOCK.NONBLOCK;
    var fd = sockets.socket(family, udp_kind, 0);
    // The system has no IPv6: use the other servers, if there are any.
    if (fd < 0 and family == AF.INET6 and common.getErrno() == .AFNOSUPPORT) {
        for (conf.servers[0..server_count]) |*address| {
            if (address.family != AF.INET6) break;
        } else {
            common.restoreCancel(old_cancel);
            return false;
        }
        family = AF.INET;
        fd = sockets.socket(family, udp_kind, 0);
    }
    const addr_len: u32 = if (family == AF.INET6) @sizeOf(common.SockAddrIn6) else @sizeOf(common.SockAddrIn);

    // With servers of both kinds, IPv4 goes through the IPv6 socket too.
    if (fd >= 0 and family == AF.INET6) {
        const IPV6_V6ONLY = 26;
        const off: c_int = 0;
        _ = sockets.setsockopt(fd, common.IPPROTO_IPV6, IPV6_V6ONLY, &off, @sizeOf(c_int));
        for (servers[0..server_count], conf.servers[0..server_count]) |*server, *address| {
            if (address.family != AF.INET) continue;
            server.in6 = .{ .port = std.mem.nativeToBig(u16, 53), .addr = address.mapped() };
        }
    }

    var local: SockAddr = .zero;
    local.any.family = @intCast(family);
    if (fd < 0 or sockets.bind(fd, &local.any, addr_len) < 0) {
        if (fd >= 0) _ = common.c.close(fd);
        common.restoreCancel(old_cancel);
        return false;
    }

    // From here on there are no errors. Every question gets no answer or one that the caller interprets.
    var fds: PollFds = @splat(.{ .fd = -1 });
    fds[queries.len] = .{ .fd = fd, .events = POLLIN };
    fds[queries.len + 1].fd = -2;

    var cleanup: common.CleanupFrame = undefined;
    common.c._pthread_cleanup_push(&cleanup, closeAll, &fds);
    common.restoreCancel(old_cancel);
    converse(queries, conf, servers[0..server_count], family, addr_len, &fds);
    common.c._pthread_cleanup_pop(&cleanup, 1);
    return true;
}

fn converse(
    queries: []Query,
    conf: *const Config,
    servers: []SockAddr,
    family: c_int,
    addr_len: u32,
    fds: *PollFds,
) void {
    const udp = &fds[queries.len];
    const timeout: c_ulong = 1000 * @as(c_ulong, conf.timeout);
    const interval = timeout / @max(conf.attempts, 1);
    // The first question that still has no answer; its buffer takes the next packet.
    var next: usize = 0;
    var servfail_retries: usize = 0;
    const start = milliseconds();
    var now = start;
    var sent = start -% interval;

    while (now -% start < timeout) : (now = milliseconds()) {
        for (queries) |*q| {
            if (!q.done()) break;
        } else return;

        if (now -% sent >= interval) {
            // Ask all servers at the same time.
            for (queries) |*q| {
                if (q.done() or q.tcp) continue;
                for (servers) |*server| ask(udp.fd, q, server, addr_len);
            }
            sent = now;
            servfail_retries = 2 * queries.len;
        }

        const wait: c_int = @bitCast(@as(c_uint, @truncate(sent +% interval -% now)));
        if (common.c.poll(fds, @intCast(queries.len + 1), wait) <= 0) continue;

        while (next < queries.len) {
            const buf = queries[next].buf;
            var from: SockAddr = .zero;
            var iov: [1]common.Iovec = .{.{ .base = buf.ptr, .len = buf.len }};
            var msg: common.MsgHdr = .{ .name = &from, .namelen = addr_len, .iov = &iov, .iovlen = 1 };
            const r = sockets.recvmsg(udp.fd, &msg, 0);
            if (r < 0) break;
            const len: usize = @intCast(r);
            if (len < 4) continue;

            // Ignore packets of others, and those that no open question goes with.
            const server = for (servers) |*server| {
                if (std.mem.eql(u8, std.mem.asBytes(server)[0..addr_len], std.mem.asBytes(&from)[0..addr_len])) break server;
            } else continue;
            const i = for (queries[next..], next..) |*q, i| {
                if (std.mem.eql(u8, buf[0..2], q.question[0..2])) break i;
            } else continue;
            const q = &queries[i];
            if (q.done() or q.tcp) continue;

            switch (buf[3] & 15) {
                0, 3 => {},
                // The server failed: ask it again at once.
                2 => {
                    if (servfail_retries != 0) {
                        servfail_retries -= 1;
                        ask(udp.fd, q, server, addr_len);
                    }
                    continue;
                },
                else => continue,
            }

            const truncated = buf[2] & 2 != 0 or msg.flags & MSG.TRUNC != 0;
            if (i != next) @memcpy(q.buf[0..len], buf[0..len]);
            if (truncated) q.tcp = true else q.answer_len = len;
            while (next < queries.len and (queries[next].done() or queries[next].tcp)) next += 1;
            if (next == queries.len) udp.events = 0;

            if (truncated) {
                const old_cancel = common.disableCancel();
                if (startTcp(&fds[i], family, server, addr_len, q)) |n| q.tcp_pos = n;
                common.restoreCancel(old_cancel);
            }
        }

        for (queries, fds[0..queries.len]) |*q, *pfd| {
            if (pfd.revents & POLLOUT == 0) continue;
            const prefix = lengthPrefix(q.question);
            var parts = q.tcpQuestion(&prefix, q.tcp_pos);
            const msg = parts.message();
            const r = sockets.sendmsg(pfd.fd, &msg, MSG.NOSIGNAL);
            if (r < 0) return;
            q.tcp_pos += @intCast(r);
            if (q.tcp_pos == q.question.len + 2) pfd.events = POLLIN;
        }

        for (queries, fds[0..queries.len]) |*q, *pfd| {
            if (pfd.revents & POLLIN == 0) continue;
            // `tcp_pos` counts the question first and then the answer.
            const received = q.tcp_pos - (q.question.len + 2);
            var parts: Parts = .init(&q.tcp_len, q.buf, received);
            var msg = parts.message();
            const r = sockets.recvmsg(pfd.fd, &msg, 0);
            if (r <= 0) return;
            q.tcp_pos += @intCast(r);
            const total = received + @as(usize, @intCast(r));
            if (total < 2) continue;
            const len = std.mem.readInt(u16, &q.tcp_len, .big);
            if (len < 13) return;
            if (total < @as(usize, len) + 2 and total < q.buf.len + 2) continue;
            const rcode = q.buf[3] & 15;
            if (rcode != 0 and rcode != 3) return;
            q.answer_len = len;
            _ = linux.close(pfd.fd);
            pfd.fd = -1;
        }
    }
}

fn ask(fd: c_int, q: *const Query, server: *const SockAddr, addr_len: u32) void {
    _ = sockets.sendto(fd, q.question.ptr, q.question.len, MSG.NOSIGNAL, &server.any, addr_len);
}

/// Makes a question with an identification that is not easy to guess.
pub fn makeQuery(q: *[dns.max_query]u8, op: c_int, name: []const u8, class: c_int, kind: c_int) ?[]u8 {
    const len = dns.writeQuery(q, op, name, class, kind) orelse return null;
    var ts: common.Timespec = undefined;
    _ = common.clockGettime(common.CLOCK_REALTIME, &ts);
    const ns: u32 = @truncate(@as(c_ulong, @bitCast(ts.nsec)));
    std.mem.writeInt(u16, q[0..2], @truncate(ns +% (ns >> 16)), .big);
    return q[0..len];
}

/// Asks the servers of resolv.conf. Gives the length of the answer, which can be more than `buf` holds, or null.
pub fn send(question: []const u8, buf: []u8) ?usize {
    var conf: Config = undefined;
    if (!conf.load()) return null;
    var queries = [1]Query{.{ .question = question, .buf = buf }};
    if (!exchange(&queries, &conf)) return null;
    const len = queries[0].answer_len;
    return if (len == 0) null else len;
}

// resolv.h

fn res_init() callconv(.c) c_int {
    return 0;
}

fn res_mkquery(
    op: c_int,
    name: [*:0]const u8,
    class: c_int,
    kind: c_int,
    data: ?[*]const u8,
    data_len: c_int,
    new_rr: ?[*]const u8,
    out: [*]u8,
    size: c_int,
) callconv(.c) c_int {
    _ = .{ data, data_len, new_rr };
    var buf: [dns.max_query]u8 = undefined;
    const question = makeQuery(&buf, op, name[0..common.lengthUpTo(name, 255)], class, kind) orelse return -1;
    if (size < question.len) return -1;
    @memcpy(out[0..question.len], question);
    return @intCast(question.len);
}

fn res_send(question: [*]const u8, len: c_int, out: [*]u8, size: c_int) callconv(.c) c_int {
    if (len < 0 or size < 0) return -1;
    const question_slice = question[0..@intCast(len)];
    const room: usize = @intCast(size);
    if (room >= 512) return @intCast(send(question_slice, out[0..room]) orelse return -1);
    var buf: [512]u8 = undefined;
    const n = send(question_slice, &buf) orelse return -1;
    const copied = @min(n, room);
    @memcpy(out[0..copied], buf[0..copied]);
    return @intCast(n);
}

fn res_query(name: [*:0]const u8, class: c_int, kind: c_int, out: [*]u8, size: c_int) callconv(.c) c_int {
    var buf: [dns.max_query]u8 = undefined;
    const question = makeQuery(&buf, 0, name[0..common.lengthUpTo(name, 255)], class, kind) orelse return -1;
    const r = res_send(question.ptr, @intCast(question.len), out, size);
    if (r < 12) return hostError(.try_again);
    return switch (out[3] & 15) {
        3 => hostError(.host_not_found),
        0 => if (out[6] == 0 and out[7] == 0) hostError(.no_data) else r,
        else => r,
    };
}

fn hostError(code: errors.HostError) c_int {
    errors.setHostError(code);
    return -1;
}

fn res_querydomain(
    name: [*:0]const u8,
    domain: [*:0]const u8,
    class: c_int,
    kind: c_int,
    out: [*]u8,
    size: c_int,
) callconv(.c) c_int {
    const name_len = common.lengthUpTo(name, 255);
    const domain_len = common.lengthUpTo(domain, 255);
    if (name_len + domain_len + 1 > 254) return -1;
    var buf: [255]u8 = undefined;
    var text: common.Text = .{ .buf = &buf };
    text.string(name[0..name_len]);
    text.char('.');
    text.string(domain[0..domain_len]);
    return res_query(text.finish(), class, kind, out, size);
}

/// `struct __res_state`. Unused; some programs want it.
const State = extern struct {
    retrans: c_int,
    retry: c_int,
    options: c_ulong,
    nscount: c_int,
    nsaddr_list: [3]common.SockAddrIn,
    id: c_ushort,
    dnsrch: [7]?[*:0]u8,
    defdname: [256]u8,
    pfcode: c_ulong,
    /// ndots:4, nsort:4, ipv6_unavail:1, unused:23
    bits: c_uint,
    sort_list: [10][2]u32,
    qhook: ?*anyopaque,
    rhook: ?*anyopaque,
    res_h_errno: c_int,
    vcsock: c_int,
    flags: c_uint,
    u: extern union {
        pad: [52]u8,
        ext: extern struct {
            nscount: u16,
            nsmap: [3]u16,
            nssocks: [3]c_int,
            nscount6: u16,
            nsinit: u16,
            nsaddrs: [3]?*common.SockAddrIn6,
            initstamp: [2]c_uint,
        },
    },
};

var state: [@sizeOf(State)]u8 align(@alignOf(State)) = @splat(0);

fn __res_state() callconv(.c) *State {
    return @ptrCast(&state);
}

test parseLiteral {
    const a = parseLiteral("192.0.2.1", AF.UNSPEC).address;
    try std.testing.expectEqual(@as(c_int, AF.INET), a.family);
    try std.testing.expectEqualSlices(u8, &.{ 192, 0, 2, 1 }, a.bytes[0..4]);
    const b = parseLiteral("fe80::1%12", AF.INET6).address;
    try std.testing.expectEqual(12, b.scope_id);
    try std.testing.expectEqual(1, b.bytes[15]);
    try std.testing.expect(parseLiteral("::1", AF.INET) == .wrong_family);
    try std.testing.expect(parseLiteral("1.2.3.4", AF.INET6) == .wrong_family);
    try std.testing.expect(parseLiteral("example.org", AF.UNSPEC) == .none);
    try std.testing.expect(parseLiteral("2001:db8::1%eth0", AF.UNSPEC) == .bad_scope);
    try std.testing.expect(parseLiteral("fe80::1%99999999999999999999999", AF.UNSPEC) == .bad_scope);
}

test "resolv.conf" {
    var conf: Config = .{};
    for ([_][]const u8{
        "# nameserver 192.0.2.9\n",
        "nameserver 192.0.2.1\n",
        "nameserver \t2001:db8::1 # second\n",
        "nameservers 192.0.2.2\n",
        "nameserver bad\n",
        "domain old.example\n",
        "search a.example  b.example\n",
        "options timeout:99 ndots:3 attempts:x\n",
    }) |line| conf.parseLine(line);
    try std.testing.expectEqual(2, conf.server_count);
    try std.testing.expectEqual(@as(c_int, AF.INET6), conf.servers[1].family);
    try std.testing.expectEqualStrings("a.example  b.example\n", conf.search);
    try std.testing.expectEqual(3, conf.dots);
    try std.testing.expectEqual(2, conf.attempts);
    try std.testing.expectEqual(60, conf.timeout);
}

test Parts {
    var a = "ab".*;
    var b = "cde".*;
    const parts: Parts = .init(&a, &b, 3);
    try std.testing.expectEqual(0, parts.iov[0].len);
    try std.testing.expectEqual(2, parts.iov[1].len);
    try std.testing.expectEqual('d', parts.iov[1].base.?[0]);
}
