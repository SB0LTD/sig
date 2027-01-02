//! DNS messages (RFC 1035) and the `ns_*` functions of `arpa/nameser.h`.

const builtin = @import("builtin");
const std = @import("std");

const common = @import("common.sig");
const symbol = common.symbol;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&dn_comp, "dn_comp");
        symbol(&dn_expand, "dn_expand");
        symbol(&dn_expand, "__dn_expand");
        symbol(&dn_skipname, "dn_skipname");

        symbol(&flag_data, "_ns_flagdata");
        symbol(&ns_get16, "ns_get16");
        symbol(&ns_get32, "ns_get32");
        symbol(&ns_put16, "ns_put16");
        symbol(&ns_put32, "ns_put32");
        symbol(&ns_initparse, "ns_initparse");
        symbol(&ns_skiprr, "ns_skiprr");
        symbol(&ns_parserr, "ns_parserr");
        symbol(&ns_name_uncompress, "ns_name_uncompress");
    }
}

// Compression of names

/// The offsets in the message where the labels of the compressed name `name` start. Empty if the name is bad.
fn labelOffsets(offsets: *[128]u16, base: [*]const u8, name: [*]const u8) []u16 {
    var n: usize = 0;
    var s = name;
    while (true) {
        while (s[0] & 0xc0 != 0) {
            if (s[0] & 0xc0 != 0xc0) return offsets[0..0];
            s = base + ((@as(usize, s[0] & 0x3f) << 8) | s[1]);
        }
        if (s[0] == 0) return offsets[0..n];
        const offset = @intFromPtr(s) - @intFromPtr(base);
        if (offset >= 0x4000 or n == offsets.len) return offsets[0..0];
        offsets[n] = @intCast(offset);
        n += 1;
        s += @as(usize, s[0]) + 1;
    }
}

/// The lengths of the labels of a name as text. Empty if the name is bad.
fn labelLengths(lengths: *[127]u8, name: []const u8) []u8 {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, name, '.');
    while (it.next()) |label| : (n += 1) {
        if (label.len == 0 or label.len > 63) return lengths[0..0];
        lengths[n] = @intCast(label.len);
    }
    return lengths[0..n];
}

const Match = struct {
    /// The length of the end of the name that was found, with the dot before it.
    len: usize = 0,
    offset: usize = 0,
};

/// The longest end of `name` that the compressed name `old` ends with too.
fn longestMatch(base: [*]const u8, old: [*]const u8, name: []const u8, lengths: []const u8) Match {
    var buf: [128]u16 = undefined;
    const offsets = labelOffsets(&buf, base, old);
    var found: Match = .{};
    var end = name.len;
    for (1..@min(offsets.len, lengths.len) + 1) |k| {
        const len: usize = lengths[lengths.len - k];
        const offset = offsets[offsets.len - k];
        end -= len;
        if (base[offset] != len or !std.mem.eql(u8, base[offset + 1 ..][0..len], name[end..][0..len])) break;
        found.offset = offset;
        found.len += len;
        if (k == lengths.len) break;
        found.len += 1;
        end -= 1;
    }
    return found;
}

fn dn_comp(
    text: [*:0]const u8,
    out: [*]u8,
    space: c_int,
    names: ?[*]?[*]const u8,
    names_end: ?[*]?[*]const u8,
) callconv(.c) c_int {
    var len = common.lengthUpTo(text, 255);
    if (len != 0 and text[len - 1] == '.') len -= 1;
    if (len > 253 or space <= 0) return -1;
    if (len == 0) {
        out[0] = 0;
        return 1;
    }
    const name = text[0..len];
    var lengths_buf: [127]u8 = undefined;
    const lengths = labelLengths(&lengths_buf, name);
    if (lengths.len == 0) return -1;

    // The first pointer is the message, the others are the names in it so far.
    var best: Match = .{};
    var count: usize = 0;
    if (names) |list| if (list[0]) |base| {
        count = 1;
        while (list[count]) |old| : (count += 1) {
            if (best.len == len) continue;
            const found = longestMatch(base, old, name, lengths);
            if (found.len > best.len) best = found;
        }
    };

    const rest = len - best.len;
    const partial = best.len != 0 and rest != 0;
    if (@as(usize, @intCast(space)) < rest + 2 + @intFromBool(partial)) return -1;
    @memcpy(out[1..][0..rest], name[0..rest]);
    var i: usize = 0;
    for (lengths) |label_len| {
        if (i >= rest) break;
        out[i] = label_len;
        i += @as(usize, label_len) + 1;
    }
    if (best.len != 0) {
        out[i] = @intCast(0xc0 | (best.offset >> 8));
        out[i + 1] = @truncate(best.offset);
        i += 2;
    } else {
        out[i] = 0;
        i += 1;
    }

    if (i > 2 and count != 0) if (names_end) |end| {
        if (@intFromPtr(names.? + count + 1) < @intFromPtr(end)) {
            names.?[count] = out;
            names.?[count + 1] = null;
        }
    };
    return @intCast(i);
}

/// Writes the name at `start` of the message as text. Gives the number of bytes that the name takes at `start`.
pub fn expandName(msg: []const u8, start: usize, out: []u8) ?usize {
    if (start >= msg.len or out.len == 0) return null;
    const room = @min(out.len, 254);
    var p = start;
    var n: usize = 0;
    var size: ?usize = null;
    // A loop of references is found by counting.
    var i: usize = 0;
    while (i < msg.len) : (i += 2) {
        const b = msg[p];
        if (b & 0xc0 != 0) {
            if (p + 1 == msg.len) return null;
            if (size == null) size = p + 2 - start;
            p = (@as(usize, b & 0x3f) << 8) | msg[p + 1];
            if (p >= msg.len) return null;
        } else if (b != 0) {
            if (n != 0) {
                out[n] = '.';
                n += 1;
            }
            p += 1;
            if (b >= msg.len - p or b >= room - n) return null;
            @memcpy(out[n..][0..b], msg[p..][0..b]);
            n += b;
            p += b;
        } else {
            out[n] = 0;
            return size orelse (p + 1 - start);
        }
    }
    return null;
}

fn dn_expand(msg: [*]const u8, end: [*]const u8, src: [*]const u8, out: [*]u8, space: c_int) callconv(.c) c_int {
    if (space <= 0) return -1;
    const len = @intFromPtr(end) - @intFromPtr(msg);
    const start = @intFromPtr(src) - @intFromPtr(msg);
    const size = expandName(msg[0..len], start, out[0..@intCast(space)]) orelse return -1;
    return @intCast(size);
}

fn skipName(text: []const u8) ?usize {
    var p: usize = 0;
    while (p < text.len) {
        const b = text[p];
        if (b == 0) return p + 1;
        if (b >= 192) return if (p + 1 < text.len) p + 2 else null;
        p += @as(usize, b) + 1;
    }
    return null;
}

fn dn_skipname(s: [*]const u8, end: [*]const u8) callconv(.c) c_int {
    if (@intFromPtr(s) >= @intFromPtr(end)) return -1;
    return @intCast(skipName(s[0 .. @intFromPtr(end) - @intFromPtr(s)]) orelse return -1);
}

// Queries and answers, for the resolver

pub const max_query = 280;

pub const RR = struct {
    pub const A = 1;
    pub const CNAME = 5;
    pub const PTR = 12;
    pub const AAAA = 28;
};

/// Makes a query for `text` whose first two bytes, the identification, are zero.
pub fn writeQuery(q: *[max_query]u8, op: c_int, text: []const u8, class: c_int, kind: c_int) ?usize {
    var name = text;
    if (std.mem.endsWith(u8, name, ".")) name.len -= 1;
    if (std.mem.endsWith(u8, name, ".")) return null;
    if (name.len > 253 or op < 0 or op > 15 or class < 0 or class > 255 or kind < 0 or kind > 255) return null;

    @memset(q, 0);
    q[2] = @intCast(op * 8 + 1);
    q[3] = 32; // AD
    q[5] = 1;
    var i: usize = 12;
    if (name.len != 0) {
        var it = std.mem.splitScalar(u8, name, '.');
        while (it.next()) |label| {
            if (label.len == 0 or label.len > 63) return null;
            q[i] = @intCast(label.len);
            @memcpy(q[i + 1 ..][0..label.len], label);
            i += label.len + 1;
        }
    }
    q[i + 2] = @intCast(kind);
    q[i + 4] = @intCast(class);
    return i + 5;
}

/// Goes through the answers of a reply. Stops early where the message is bad.
pub const Answers = struct {
    msg: []const u8,
    pos: usize = 12,
    left: usize,

    pub const Answer = struct {
        kind: u8,
        /// Where its data starts in the message.
        start: usize,
        data: []const u8,
    };

    pub fn init(msg: []const u8) Answers {
        var self: Answers = .{ .msg = msg, .left = 0 };
        if (msg.len < 12 or msg[3] & 15 != 0) return self;
        for (0..@as(usize, msg[4]) * 256 + msg[5]) |_| {
            self.skipLabels();
            if (self.pos + 6 > msg.len) return self;
            self.pos += @as(usize, 5) + @intFromBool(msg[self.pos] != 0);
        }
        self.left = @as(usize, msg[6]) * 256 + msg[7];
        return self;
    }

    /// To the zero or reference at the end of a name.
    fn skipLabels(self: *Answers) void {
        while (self.pos < self.msg.len and self.msg[self.pos] -% 1 < 127) self.pos += 1;
    }

    pub fn next(self: *Answers) ?Answer {
        if (self.left == 0) return null;
        self.left -= 1;
        const msg = self.msg;
        self.skipLabels();
        if (self.pos + 12 > msg.len) return self.stop();
        self.pos += @as(usize, 1) + @intFromBool(msg[self.pos] != 0);
        const head = msg[self.pos..];
        if (head.len < 10) return self.stop();
        const len = std.mem.readInt(u16, head[8..10], .big);
        if (len > head.len - 10) return self.stop();
        const start = self.pos + 10;
        self.pos = start + len;
        return .{ .kind = head[1], .start = start, .data = msg[start..][0..len] };
    }

    fn stop(self: *Answers) ?Answer {
        self.left = 0;
        return null;
    }
};

// arpa/nameser.h

const FlagData = extern struct {
    mask: c_int,
    shift: c_int,
};

const flag_data = [_]FlagData{
    .{ .mask = 0x8000, .shift = 15 },
    .{ .mask = 0x7800, .shift = 11 },
    .{ .mask = 0x0400, .shift = 10 },
    .{ .mask = 0x0200, .shift = 9 },
    .{ .mask = 0x0100, .shift = 8 },
    .{ .mask = 0x0080, .shift = 7 },
    .{ .mask = 0x0040, .shift = 6 },
    .{ .mask = 0x0020, .shift = 5 },
    .{ .mask = 0x0010, .shift = 4 },
    .{ .mask = 0x000f, .shift = 0 },
} ++ @as([6]FlagData, @splat(.{ .mask = 0, .shift = 0 }));

const section_count = 4;

const Message = extern struct {
    msg: [*]const u8,
    end: [*]const u8,
    id: u16,
    flags: u16,
    counts: [section_count]u16,
    sections: [section_count]?[*]const u8,
    section: c_uint,
    record: c_int,
    pos: ?[*]const u8,

    /// The bytes from `pos` on.
    fn rest(m: *const Message) []const u8 {
        const p = m.pos.?;
        return p[0 .. @intFromPtr(m.end) - @intFromPtr(p)];
    }

    fn advance(m: *Message, n: usize) void {
        m.pos = m.pos.? + n;
    }

    fn goTo(m: *Message, section: c_uint) void {
        m.record = 0;
        m.pos = m.sections[section];
    }
};

const Record = extern struct {
    name: [1025]u8,
    kind: u16,
    class: u16,
    ttl: u32,
    data_len: u16,
    data: ?[*]const u8,
};

fn ns_get16(p: [*]const u8) callconv(.c) c_uint {
    return std.mem.readInt(u16, p[0..2], .big);
}

fn ns_get32(p: [*]const u8) callconv(.c) c_ulong {
    return std.mem.readInt(u32, p[0..4], .big);
}

fn ns_put16(value: c_uint, p: [*]u8) callconv(.c) void {
    std.mem.writeInt(u16, p[0..2], @truncate(value), .big);
}

fn ns_put32(value: c_ulong, p: [*]u8) callconv(.c) void {
    std.mem.writeInt(u32, p[0..4], @truncate(value), .big);
}

fn badMessage() c_int {
    common.setErrno(.MSGSIZE);
    return -1;
}

/// The size of `count` records, which have only a name, a type and a class in the question section.
fn recordsSize(text: []const u8, is_question: bool, count: c_int) ?usize {
    var p: usize = 0;
    for (0..@as(usize, @intCast(@max(count, 0)))) |_| {
        p += skipName(text[p..]) orelse return null;
        if (4 > text.len - p) return null;
        p += 4;
        if (is_question) continue;
        if (6 > text.len - p) return null;
        const len = std.mem.readInt(u16, text[p + 4 ..][0..2], .big);
        p += 6;
        if (len > text.len - p) return null;
        p += len;
    }
    return p;
}

fn ns_skiprr(ptr: [*]const u8, end: [*]const u8, section: c_uint, count: c_int) callconv(.c) c_int {
    const text = ptr[0 .. @intFromPtr(end) -| @intFromPtr(ptr)];
    return @intCast(recordsSize(text, section == 0, count) orelse return badMessage());
}

fn ns_initparse(msg: [*]const u8, len: c_int, m: *Message) callconv(.c) c_int {
    const size: usize = @intCast(@max(len, 0));
    m.msg = msg;
    m.end = msg + size;
    if (size < 12) return badMessage();
    m.id = std.mem.readInt(u16, msg[0..2], .big);
    m.flags = std.mem.readInt(u16, msg[2..4], .big);
    var pos: usize = 12;
    for (&m.counts, &m.sections, 0..) |*count, *start, i| {
        count.* = std.mem.readInt(u16, msg[4 + 2 * i ..][0..2], .big);
        start.* = null;
    }
    for (m.counts, &m.sections, 0..) |count, *start, i| {
        if (count == 0) continue;
        start.* = msg + pos;
        pos += recordsSize(msg[pos..size], i == 0, count) orelse return badMessage();
    }
    if (pos != size) return badMessage();
    m.section = section_count;
    m.record = -1;
    m.pos = null;
    return 0;
}

fn ns_parserr(m: *Message, section: c_uint, wanted: c_int, rr: *Record) callconv(.c) c_int {
    if (section >= section_count) return noRecord();
    if (section != m.section) {
        m.section = section;
        m.goTo(section);
    }
    const number = if (wanted == -1) m.record else wanted;
    if (number < 0 or number >= m.counts[section]) return noRecord();
    if (number < m.record) m.goTo(section);
    if (number > m.record) {
        m.advance(recordsSize(m.rest(), section == 0, number - m.record) orelse return badMessage());
        m.record = number;
    }

    const size = ns_name_uncompress(m.msg, m.end, m.pos.?, &rr.name, rr.name.len);
    if (size < 0) return -1;
    m.advance(@intCast(size));
    const head = m.rest();
    if (head.len < 4) return badMessage();
    rr.kind = std.mem.readInt(u16, head[0..2], .big);
    rr.class = std.mem.readInt(u16, head[2..4], .big);
    if (section != 0) {
        if (head.len < 10) return badMessage();
        rr.ttl = std.mem.readInt(u32, head[4..8], .big);
        rr.data_len = std.mem.readInt(u16, head[8..10], .big);
        if (rr.data_len > head.len - 10) return badMessage();
        rr.data = head[10..].ptr;
        m.advance(@as(usize, 10) + rr.data_len);
    } else {
        m.advance(4);
        rr.ttl = 0;
        rr.data_len = 0;
        rr.data = null;
    }
    m.record += 1;
    if (m.record > m.counts[section]) {
        m.section = section + 1;
        if (m.section == section_count) {
            m.record = -1;
            m.pos = null;
        } else m.record = 0;
    }
    return 0;
}

fn noRecord() c_int {
    common.setErrno(.NODEV);
    return -1;
}

fn ns_name_uncompress(
    msg: [*]const u8,
    end: [*]const u8,
    src: [*]const u8,
    out: [*]u8,
    size: usize,
) callconv(.c) c_int {
    const r = dn_expand(msg, end, src, out, @truncate(@as(isize, @bitCast(size))));
    return if (r < 0) badMessage() else r;
}

// RFC 1035, 4.1.4: F.ISI.ARPA, FOO.F.ISI.ARPA, ARPA and the root.
const rfc1035: []const u8 = "-" ** 20 ++ "\x01F\x03ISI\x04ARPA\x00" ++ "-" ** 8 ++
    "\x03FOO\xc0\x14" ++ "-" ** 18 ++ "\xc0\x1a" ++ "-" ** 26 ++ "\x00";

test expandName {
    var out: [256]u8 = undefined;
    const cases = [_]struct { usize, usize, []const u8 }{
        .{ 20, 12, "F.ISI.ARPA" },
        .{ 40, 6, "FOO.F.ISI.ARPA" },
        .{ 64, 2, "ARPA" },
        .{ 92, 1, "" },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case[1], expandName(rfc1035, case[0], &out).?);
        try std.testing.expectEqualStrings(case[2], std.mem.sliceTo(&out, 0));
    }
    try std.testing.expectEqual(null, expandName(rfc1035, 40, out[0..14]));
    try std.testing.expectEqual(null, expandName("\xc0\x00", 0, &out));
    try std.testing.expectEqual(null, expandName("\x05abc", 0, &out));
}

test dn_comp {
    var msg: [64]u8 = undefined;
    var names: [5]?[*]const u8 = .{ &msg, null, null, null, null };
    const end = names[0..].ptr + names.len;
    try std.testing.expectEqual(12, dn_comp("F.ISI.ARPA", msg[20..], 44, &names, end));
    try std.testing.expectEqualStrings("\x01F\x03ISI\x04ARPA\x00", msg[20..32]);
    try std.testing.expectEqual(6, dn_comp("FOO.F.ISI.ARPA.", msg[40..], 6, &names, end));
    try std.testing.expectEqualStrings("\x03FOO\xc0\x14", msg[40..46]);
    try std.testing.expectEqual(-1, dn_comp("FOO.F.ISI.ARPA", msg[50..], 1, &names, end));
    try std.testing.expectEqual(2, dn_comp("ARPA", msg[50..], 2, &names, end));
    try std.testing.expectEqualStrings("\xc0\x1a", msg[50..52]);
    try std.testing.expectEqual(1, dn_comp("", msg[50..], 1, &names, end));
    try std.testing.expectEqual(-1, dn_comp("a..b", msg[50..], 14, null, null));
    try std.testing.expectEqual(@as(?[*]const u8, msg[40..].ptr), names[2]);
    try std.testing.expectEqual(null, names[3]);
}

test "query and answers" {
    var q: [max_query]u8 = undefined;
    const len = writeQuery(&q, 0, "a.example.", 1, RR.AAAA).?;
    try std.testing.expectEqualStrings("\x00\x00\x01\x20\x00\x01\x00\x00\x00\x00\x00\x00" ++
        "\x01a\x07example\x00\x00\x1c\x00\x01", q[0..len]);
    try std.testing.expectEqual(17, writeQuery(&q, 0, ".", 1, 2).?);
    try std.testing.expectEqual(null, writeQuery(&q, 0, "a..", 1, 1));
    try std.testing.expectEqual(null, writeQuery(&q, 0, ".a", 1, 1));
    try std.testing.expectEqual(null, writeQuery(&q, 0, "a", 1, 256));

    const reply = "\x12\x34\x81\x80\x00\x01\x00\x02\x00\x00\x00\x00" ++ "\x01a\x00\x00\x01\x00\x01" ++
        "\xc0\x0c\x00\x05\x00\x01\x00\x00\x00\x09\x00\x04\x01b\xc0\x0c" ++
        "\x01b\xc0\x0c\x00\x01\x00\x01\x00\x00\x00\x09\x00\x04\x7f\x00\x00\x01";
    var it: Answers = .init(reply);
    const alias = it.next().?;
    try std.testing.expectEqual(RR.CNAME, alias.kind);
    var out: [256]u8 = undefined;
    try std.testing.expectEqual(4, expandName(reply, alias.start, &out).?);
    try std.testing.expectEqualStrings("b.a", std.mem.sliceTo(&out, 0));
    const addr = it.next().?;
    try std.testing.expectEqual(RR.A, addr.kind);
    try std.testing.expectEqualStrings("\x7f\x00\x00\x01", addr.data);
    try std.testing.expectEqual(null, it.next());

    var cut: Answers = .init(reply[0 .. reply.len - 1]);
    _ = cut.next().?;
    try std.testing.expectEqual(null, cut.next());

    var message: Message = undefined;
    try std.testing.expectEqual(0, ns_initparse(reply, reply.len, &message));
    try std.testing.expectEqual(0x1234, message.id);
    var record: Record = undefined;
    try std.testing.expectEqual(0, ns_parserr(&message, 1, 1, &record));
    try std.testing.expectEqualStrings("b.a", std.mem.sliceTo(&record.name, 0));
    try std.testing.expectEqual(9, record.ttl);
    try std.testing.expectEqualStrings("\x7f\x00\x00\x01", record.data.?[0..record.data_len]);
    try std.testing.expectEqual(0, ns_parserr(&message, 1, 0, &record));
    try std.testing.expectEqual(RR.CNAME, record.kind);
}
