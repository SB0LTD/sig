//! Network interfaces: their names, numbers and addresses, mostly by way of rtnetlink.

const builtin = @import("builtin");
const std = @import("std");
const linux = std.os.linux;
const native_endian = builtin.cpu.arch.endian();

const common = @import("common.sig");
const inet = @import("inet.sig");
const sockets = @import("socket.sig");
const symbol = common.symbol;
const AF = common.AF;
const SOCK = common.SOCK;
const SockAddrAny = common.SockAddrAny;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&if_nametoindex, "if_nametoindex");
        symbol(&if_indextoname, "if_indextoname");
        symbol(&if_nameindex, "if_nameindex");
        symbol(&if_freenameindex, "if_freenameindex");
        symbol(&getifaddrs, "getifaddrs");
        symbol(&freeifaddrs, "freeifaddrs");
    }
}

pub const IF_NAMESIZE = 16;

// Names and numbers

/// `struct ifreq`
const Request = extern struct {
    name: [IF_NAMESIZE]u8,
    value: extern union {
        index: c_int,
        /// `struct ifmap` is the largest member.
        map: [3]c_ulong,
    },
};

/// Gives whether the kernel answered; `errno` if not.
fn ask(kind: c_int, request: *Request) bool {
    const fd = sockets.socket(AF.UNIX, SOCK.DGRAM | SOCK.CLOEXEC, 0);
    if (fd < 0) return false;
    defer _ = linux.close(fd);
    return common.result(common.syscall(.ioctl, false, .{ fd, kind, request })) >= 0;
}

/// Zero if there is no such interface.
pub fn indexOfName(name: []const u8) c_uint {
    const SIOCGIFINDEX = 0x8933;
    var request: Request = .{ .name = @splat(0), .value = .{ .map = @splat(0) } };
    const len = @min(name.len, request.name.len);
    @memcpy(request.name[0..len], name[0..len]);
    return if (ask(SIOCGIFINDEX, &request)) @bitCast(request.value.index) else 0;
}

fn if_nametoindex(name: [*:0]const u8) callconv(.c) c_uint {
    return indexOfName(name[0..common.lengthUpTo(name, IF_NAMESIZE)]);
}

pub fn if_indextoname(index: c_uint, out: *[IF_NAMESIZE]u8) callconv(.c) ?[*]u8 {
    const SIOCGIFNAME = 0x8910;
    var request: Request = .{ .name = @splat(0), .value = .{ .map = @splat(0) } };
    request.value.index = @bitCast(index);
    if (!ask(SIOCGIFNAME, &request)) {
        if (common.getErrno() == .NODEV) common.setErrno(.NXIO);
        return null;
    }
    const name = std.mem.sliceTo(&request.name, 0);
    out.* = @splat(0);
    @memcpy(out[0..name.len], name);
    return out;
}

// rtnetlink

const RTM_NEWLINK = 16;
const RTM_GETLINK = 18;
const RTM_GETADDR = 22;

const IFLA = struct {
    const ADDRESS = 1;
    const BROADCAST = 2;
    const IFNAME = 3;
    const STATS = 7;
};

const IFA = struct {
    const ADDRESS = 1;
    const LOCAL = 2;
    const LABEL = 3;
    const BROADCAST = 4;
};

const MsgHeader = extern struct {
    len: u32,
    kind: u16,
    flags: u16,
    seq: u32,
    pid: u32,
};

/// `struct ifinfomsg`
const LinkInfo = extern struct {
    family: u8,
    pad: u8,
    kind: u16,
    index: c_int,
    flags: c_uint,
    change: c_uint,
};

/// `struct ifaddrmsg`
const AddrInfo = extern struct {
    family: u8,
    prefix_len: u8,
    flags: u8,
    scope: u8,
    index: u32,
};

const Attributes = struct {
    rest: []const u8,

    const Attribute = struct {
        kind: u16,
        data: []const u8,
    };

    fn next(it: *Attributes) ?Attribute {
        if (it.rest.len < 4) return null;
        const len = std.mem.readInt(u16, it.rest[0..2], native_endian);
        const kind = std.mem.readInt(u16, it.rest[2..4], native_endian);
        if (len < 4 or len > it.rest.len) return null;
        defer it.rest = it.rest[@min(std.mem.alignForward(usize, len, 4), it.rest.len)..];
        return .{ .kind = kind, .data = it.rest[4..len] };
    }
};

/// What the kernel says about a link, or about an address of a link.
const Info = union(enum) {
    link: LinkInfo,
    addr: AddrInfo,

    fn parse(kind: u16, body: []const u8, attributes: *Attributes) ?Info {
        if (kind == RTM_NEWLINK) return .{ .link = take(LinkInfo, body, attributes) orelse return null };
        return .{ .addr = take(AddrInfo, body, attributes) orelse return null };
    }

    fn take(comptime T: type, body: []const u8, attributes: *Attributes) ?T {
        if (body.len < @sizeOf(T)) return null;
        var info: T = undefined;
        @memcpy(std.mem.asBytes(&info), body[0..@sizeOf(T)]);
        attributes.* = .{ .rest = body[@sizeOf(T)..] };
        return info;
    }
};

/// Asks for all entries of one kind and gives them to `ctx.add`, which returns false to stop.
fn dump(fd: c_int, seq: u32, kind: u16, family: u8, ctx: anytype) bool {
    const NLM_F_REQUEST = 1;
    const NLM_F_DUMP = 0x300;
    const NLMSG_ERROR = 2;
    const NLMSG_DONE = 3;

    const RequestMsg = extern struct {
        header: MsgHeader,
        family: u8,
        pad: [3]u8 = @splat(0),
    };
    const request: RequestMsg = .{
        .header = .{
            .len = @sizeOf(RequestMsg),
            .kind = kind,
            .flags = NLM_F_DUMP | NLM_F_REQUEST,
            .seq = seq,
            .pid = 0,
        },
        .family = family,
    };
    if (sockets.send(fd, &request, @sizeOf(RequestMsg), 0) < 0) return false;

    var buf: [8192]u8 align(4) = undefined;
    while (true) {
        const n = sockets.recv(fd, &buf, buf.len, common.MSG.DONTWAIT);
        if (n <= 0) return false;
        var rest: []const u8 = buf[0..@intCast(n)];
        while (rest.len >= @sizeOf(MsgHeader)) {
            var header: MsgHeader = undefined;
            @memcpy(std.mem.asBytes(&header), rest[0..@sizeOf(MsgHeader)]);
            if (header.kind == NLMSG_DONE) return true;
            if (header.kind == NLMSG_ERROR) return false;
            if (header.len < @sizeOf(MsgHeader) or header.len > rest.len) return false;
            if (!ctx.add(header.kind, rest[@sizeOf(MsgHeader)..header.len])) return false;
            rest = rest[@min(std.mem.alignForward(usize, header.len, 4), rest.len)..];
        }
    }
}

/// All links, then all addresses of the family.
fn enumerate(addr_family: u8, ctx: anytype) bool {
    const NETLINK_ROUTE = 0;
    const fd = sockets.socket(AF.NETLINK, SOCK.RAW | SOCK.CLOEXEC, NETLINK_ROUTE);
    if (fd < 0) return false;
    defer _ = linux.close(fd);
    return dump(fd, 1, RTM_GETLINK, AF.UNSPEC, ctx) and dump(fd, 2, RTM_GETADDR, addr_family, ctx);
}

const hash_size = 64;

// if_nameindex

const IfNameIndex = extern struct {
    index: c_uint,
    name: ?[*]u8,
};

const NameList = struct {
    len: usize = 0,
    capacity: usize = 0,
    /// Of all names together, with their zeros.
    text_len: usize = 0,
    entries: ?[*]Entry = null,
    /// One more than the place in `entries` of the newest entry; zero for none.
    hash: [hash_size]usize = @splat(0),

    const Entry = struct {
        hash_next: usize,
        index: u32,
        len: u8,
        name: [IF_NAMESIZE]u8,
    };

    fn add(list: *NameList, kind: u16, body: []const u8) bool {
        var attributes: Attributes = undefined;
        const info = Info.parse(kind, body, &attributes) orelse return true;
        const index: u32 = switch (info) {
            .link => |link| @bitCast(link.index),
            .addr => |addr| addr.index,
        };
        const wanted: u16 = if (info == .link) IFLA.IFNAME else IFA.LABEL;
        const data = while (attributes.next()) |attribute| {
            if (attribute.kind == wanted) break attribute.data;
        } else return true;
        if (data.len == 0 or data.len - 1 > IF_NAMESIZE) return true;
        const name = data[0 .. data.len - 1];

        const bucket = &list.hash[index % hash_size];
        var i = bucket.*;
        while (i != 0) {
            const entry = &list.entries.?[i - 1];
            if (entry.index == index and std.mem.eql(u8, entry.name[0..entry.len], name)) return true;
            i = entry.hash_next;
        }

        if (list.len == list.capacity) {
            const capacity = if (list.capacity == 0) 8 else list.capacity * 2 + 1;
            const size = std.math.mul(usize, capacity, @sizeOf(Entry)) catch return false;
            list.entries = @ptrCast(@alignCast(common.c.realloc(list.entries, size) orelse return false));
            list.capacity = capacity;
        }
        const entry = &list.entries.?[list.len];
        entry.* = .{ .hash_next = bucket.*, .index = index, .len = @intCast(name.len), .name = undefined };
        @memcpy(entry.name[0..name.len], name);
        list.len += 1;
        list.text_len += name.len + 1;
        bucket.* = list.len;
        return true;
    }

    fn toC(list: *const NameList) ?[*]IfNameIndex {
        const size = (list.len + 1) * @sizeOf(IfNameIndex);
        const memory: [*]u8 = @ptrCast(common.c.malloc(size + list.text_len) orelse return null);
        const out: [*]IfNameIndex = @ptrCast(@alignCast(memory));
        var text = memory + size;
        for (0..list.len) |i| {
            const entry = &list.entries.?[i];
            out[i] = .{ .index = entry.index, .name = text };
            @memcpy(text[0..entry.len], entry.name[0..entry.len]);
            text[entry.len] = 0;
            text += @as(usize, entry.len) + 1;
        }
        out[list.len] = .{ .index = 0, .name = null };
        return out;
    }
};

fn if_nameindex() callconv(.c) ?[*]IfNameIndex {
    const old_cancel = common.disableCancel();
    var list: NameList = .{};
    const out = if (enumerate(AF.INET, &list)) list.toC() else null;
    common.restoreCancel(old_cancel);
    common.c.free(list.entries);
    // Also on success, as musl.
    common.setErrno(.NOBUFS);
    return out;
}

fn if_freenameindex(list: ?[*]IfNameIndex) callconv(.c) void {
    common.c.free(list);
}

// getifaddrs

const IfAddrs = extern struct {
    next: ?*IfAddrs,
    name: ?[*]u8,
    flags: c_uint,
    addr: ?*SockAddrAny,
    netmask: ?*SockAddrAny,
    /// The broadcast address, or the other end of a point-to-point link.
    other: ?*SockAddrAny,
    data: ?*anyopaque,
};

/// `struct sockaddr_ll`, but with room for the longer addresses of Infiniband.
const SockAddrLink = extern struct {
    family: u16,
    protocol: u16,
    index: c_int,
    hardware: u16,
    packet: u8,
    len: u8,
    addr: [24]u8,
};

const AnyAddr = extern union {
    any: SockAddrAny,
    link: SockAddrLink,
    in: common.SockAddrIn,
    in6: common.SockAddrIn6,

    /// Gives null, and changes nothing, for an address that is too short or of another family.
    fn set(sa: *AnyAddr, family: u8, bytes: []const u8, index: u32) ?*SockAddrAny {
        switch (family) {
            AF.INET => {
                if (bytes.len < 4) return null;
                sa.in.addr = bytes[0..4].*;
            },
            AF.INET6 => {
                if (bytes.len < 16) return null;
                sa.in6.addr = bytes[0..16].*;
                if (inet.isLinkLocal(bytes[0..16]) or inet.isMulticastLinkLocal(bytes[0..16])) sa.in6.scope_id = index;
            },
            else => return null,
        }
        sa.any.family = family;
        return &sa.any;
    }

    fn setLink(sa: *AnyAddr, bytes: []const u8, info: *const LinkInfo) ?*SockAddrAny {
        if (bytes.len > sa.link.addr.len) return null;
        sa.link.family = AF.PACKET;
        sa.link.index = info.index;
        sa.link.hardware = info.kind;
        sa.link.len = @intCast(bytes.len);
        @memcpy(sa.link.addr[0..bytes.len], bytes);
        return &sa.any;
    }
};

fn netmask(prefix_len: u8) [16]u8 {
    var mask: [16]u8 = @splat(0);
    const bits = @min(prefix_len, 128);
    @memset(mask[0 .. bits / 8], 0xff);
    if (bits < 128) mask[bits / 8] = @truncate(@as(u16, 0xff00) >> @intCast(bits % 8));
    return mask;
}

const AddrList = struct {
    first: ?*IfAddrs = null,
    last: ?*IfAddrs = null,
    hash: [hash_size]?*Entry = @splat(null),

    /// One block from `calloc` that the program frees through its first member. Statistics follow it.
    const Entry = extern struct {
        ifa: IfAddrs,
        hash_next: ?*Entry,
        addr: AnyAddr,
        netmask: AnyAddr,
        other: AnyAddr,
        index: u32,
        name: [IF_NAMESIZE + 1]u8,

        fn create(extra: usize) ?*Entry {
            return @ptrCast(@alignCast(common.c.calloc(1, @sizeOf(Entry) + extra)));
        }

        fn setName(entry: *Entry, name: []const u8) void {
            if (name.len >= entry.name.len) return;
            @memcpy(entry.name[0..name.len], name);
            entry.ifa.name = &entry.name;
        }
    };

    fn add(list: *AddrList, kind: u16, body: []const u8) bool {
        var attributes: Attributes = undefined;
        const entry = switch (Info.parse(kind, body, &attributes) orelse return true) {
            .link => |info| link: {
                const new = linkEntry(&info, attributes) orelse return false;
                if (new.ifa.name != null) {
                    const bucket = &list.hash[new.index % hash_size];
                    new.hash_next = bucket.*;
                    bucket.* = new;
                }
                break :link new;
            },
            .addr => |info| addr: {
                var it = list.hash[info.index % hash_size];
                const of_link = while (it) |link| : (it = link.hash_next) {
                    if (link.index == info.index) break link;
                } else return true;
                break :addr addrEntry(&info, attributes, of_link) orelse return false;
            },
        };

        if (entry.ifa.name == null) {
            common.c.free(entry);
            return true;
        }
        if (list.last) |last| last.next = &entry.ifa else list.first = &entry.ifa;
        list.last = &entry.ifa;
        return true;
    }

    fn linkEntry(info: *const LinkInfo, attributes: Attributes) ?*Entry {
        var it = attributes;
        const stats_len = while (it.next()) |attribute| {
            if (attribute.kind == IFLA.STATS) break attribute.data.len;
        } else 0;
        const entry = Entry.create(stats_len) orelse return null;
        entry.index = @bitCast(info.index);
        entry.ifa.flags = info.flags;

        it = attributes;
        while (it.next()) |attribute| switch (attribute.kind) {
            IFLA.IFNAME => entry.setName(attribute.data),
            IFLA.ADDRESS => if (entry.addr.setLink(attribute.data, info)) |sa| {
                entry.ifa.addr = sa;
            },
            IFLA.BROADCAST => if (entry.other.setLink(attribute.data, info)) |sa| {
                entry.ifa.other = sa;
            },
            IFLA.STATS => if (entry.ifa.data == null) {
                const stats = @as([*]u8, @ptrCast(entry)) + @sizeOf(Entry);
                @memcpy(stats[0..stats_len], attribute.data);
                entry.ifa.data = stats;
            },
            else => {},
        };
        return entry;
    }

    fn addrEntry(info: *const AddrInfo, attributes: Attributes, of_link: *const Entry) ?*Entry {
        const entry = Entry.create(0) orelse return null;
        const ifa = &entry.ifa;
        ifa.name = of_link.ifa.name;
        ifa.flags = of_link.ifa.flags;

        var it = attributes;
        while (it.next()) |attribute| switch (attribute.kind) {
            // After IFA_LOCAL this is the other end.
            IFA.ADDRESS => if (ifa.addr != null) {
                if (entry.other.set(info.family, attribute.data, info.index)) |sa| ifa.other = sa;
            } else {
                ifa.addr = entry.addr.set(info.family, attribute.data, info.index);
            },
            IFA.BROADCAST => if (entry.other.set(info.family, attribute.data, info.index)) |sa| {
                ifa.other = sa;
            },
            IFA.LOCAL => {
                // With an address already there this is a point-to-point link, and that was the other end.
                if (ifa.addr != null) {
                    entry.other = entry.addr;
                    ifa.other = &entry.other.any;
                    @memset(std.mem.asBytes(&entry.addr), 0);
                }
                if (entry.addr.set(info.family, attribute.data, info.index)) |sa| ifa.addr = sa;
            },
            IFA.LABEL => entry.setName(attribute.data),
            else => {},
        };
        if (ifa.addr != null) ifa.netmask = entry.netmask.set(info.family, &netmask(info.prefix_len), 0);
        return entry;
    }
};

fn getifaddrs(out: *?*IfAddrs) callconv(.c) c_int {
    var list: AddrList = .{};
    if (!enumerate(AF.UNSPEC, &list)) {
        freeifaddrs(list.first);
        return -1;
    }
    out.* = list.first;
    return 0;
}

fn freeifaddrs(list: ?*IfAddrs) callconv(.c) void {
    var it = list;
    while (it) |ifa| {
        it = ifa.next;
        common.c.free(ifa);
    }
}

test netmask {
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0xff, 0xfe, 0 }, netmask(23)[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0, 0, 0 }, netmask(8)[0..4]);
    const full: [16]u8 = @splat(0xff);
    try std.testing.expectEqual(full, netmask(128));
}

test Attributes {
    var bytes: [13]u8 = @splat(0);
    std.mem.writeInt(u16, bytes[0..2], 5, native_endian);
    std.mem.writeInt(u16, bytes[2..4], IFA.LABEL, native_endian);
    bytes[4] = 'x';
    std.mem.writeInt(u16, bytes[8..10], 5, native_endian);
    std.mem.writeInt(u16, bytes[10..12], IFA.LOCAL, native_endian);
    var it: Attributes = .{ .rest = &bytes };
    const first = it.next().?;
    try std.testing.expectEqual(IFA.LABEL, first.kind);
    try std.testing.expectEqualStrings("x", first.data);
    try std.testing.expectEqual(IFA.LOCAL, it.next().?.kind);
    try std.testing.expectEqual(null, it.next());
}
