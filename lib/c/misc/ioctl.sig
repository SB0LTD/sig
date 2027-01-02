//! `ioctl`, with a translation for systems of before times had 64 bits on processors with 32: they
//! do not know the requests whose structures have such times, only the older ones.

const builtin = @import("builtin");
const std = @import("std");

const symbol = @import("../../c.sig").symbol;

const sys = @import("../sys/call.sig");

comptime {
    if (builtin.target.isMuslLibC()) symbol(&ioctl, "ioctl");
}

fn ioctl(fd: c_int, request: c_int, ...) callconv(.c) c_int {
    var ap = @cVaStart();
    const arg = @cVaArg(&ap, ?*anyopaque);
    @cVaEnd(&ap);
    const r = sys.call(.ioctl, .{ fd, request, arg });
    if (sys.long32 and !sys.is_x32) {
        if (r == sys.neg(.NOTTY) and request != 0) return sys.int(callOld(fd, request, arg));
    }
    return sys.int(r);
}

fn callOld(fd: c_int, request: c_int, arg: ?*anyopaque) isize {
    for (&translations) |*t| {
        if (t.new != request) continue;
        const new: [*]u8 = @ptrCast(arg.?);
        var old: [256]u8 align(8) = undefined;
        if (t.writes) t.convert(&old, new, .to_old);
        const r = sys.call(.ioctl, .{ fd, t.old, &old });
        if (r >= 0 and t.reads) t.convert(&old, new, .to_new);
        return r;
    }
    return sys.neg(.NOTTY);
}

const Direction = enum { to_old, to_new };

/// A structure: its old size and where the times of 32 bits are in it.
const Layout = struct {
    size: usize,
    times: []const usize = &.{},
    /// Times are at multiples of 8 in the new structure, also where C aligns them to less.
    aligned: bool = true,

    fn convert(layout: Layout, old: [*]u8, new: [*]u8, direction: Direction) void {
        var old_at: usize = 0;
        var new_at: usize = 0;
        for (layout.times) |time_at| {
            const len = time_at - old_at;
            copy(old + old_at, new + new_at, len, direction);
            old_at += len;
            new_at = std.mem.alignForward(usize, new_at + len, if (layout.aligned) 8 else time_align);
            switch (direction) {
                .to_old => {
                    const time = std.mem.bytesToValue(i64, new[new_at..][0..8]);
                    old[old_at..][0..4].* = std.mem.toBytes(@as(i32, @truncate(time)));
                },
                .to_new => {
                    const time = std.mem.bytesToValue(i32, old[old_at..][0..4]);
                    new[new_at..][0..8].* = std.mem.toBytes(@as(i64, time));
                },
            }
            old_at += 4;
            new_at += 8;
        }
        copy(old + old_at, new + new_at, layout.size - old_at, direction);
    }

    fn copy(old: [*]u8, new: [*]u8, len: usize, direction: Direction) void {
        switch (direction) {
            .to_old => @memcpy(old[0..len], new[0..len]),
            .to_new => @memcpy(new[0..len], old[0..len]),
        }
    }
};

const time_align = @offsetOf(extern struct { _: u8, time: c_longlong }, "time");

/// How large a structure of `size` bytes becomes whose `timeval` is at 4 more than a multiple of 8.
fn grown(comptime size: usize) u32 {
    return @sizeOf(extern struct { _: c_int, time: c_longlong, rest: [size - 4]u8 });
}

const Translation = struct {
    new: c_int,
    old: c_int,
    /// What the program gives to the system, and what it gets.
    writes: bool,
    reads: bool,
    layout: union(enum) { one: Layout, sync_ptr },

    fn read(new: c_int, old: c_int, layout: Layout) Translation {
        return .{ .new = new, .old = old, .writes = false, .reads = true, .layout = .{ .one = layout } };
    }
    fn write(new: c_int, old: c_int, layout: Layout) Translation {
        return .{ .new = new, .old = old, .writes = true, .reads = false, .layout = .{ .one = layout } };
    }
    fn both(new: c_int, old: c_int, layout: Layout) Translation {
        return .{ .new = new, .old = old, .writes = true, .reads = true, .layout = .{ .one = layout } };
    }

    fn convert(t: *const Translation, old: [*]u8, new: [*]u8, direction: Direction) void {
        switch (t.layout) {
            .one => |layout| layout.convert(old, new, direction),
            .sync_ptr => {
                // Flags, snd_pcm_mmap_status and the two numbers of snd_pcm_mmap_control, whose
                // places in the system's new structure are wrong by mistake where the highest
                // byte is first.
                const number: Layout = .{ .size = 4 };
                const status: Layout = .{ .size = 32, .times = &.{ 8, 12, 16, 24, 28 } };
                const shift: usize = if (builtin.cpu.arch.endian() == .big) 4 else 0;
                number.convert(old, new, direction);
                status.convert(old + 4, new + 8, direction);
                number.convert(old + 68, new + 72 + shift, direction);
                number.convert(old + 72, new + 76 + 3 * shift, direction);
            },
        }
    }
};

const plain_pair: Layout = .{ .size = 8, .times = &.{ 0, 4 }, .aligned = false };
const sound_status: Layout = .{ .size = 108, .times = &.{ 4, 8, 12, 16, 52, 56, 60, 64 } };
const video_buffer: Layout = .{ .size = 68, .times = &.{ 20, 24 } };
const VideoEvent = extern struct { a: u32, b: [8]c_ulonglong, c: [2]u32, time: [2]u32, d: [9]u32 };

const translations = blk: {
    const ior = sys.ior;
    const iow = sys.iow;
    const iowr = sys.iowr;
    const read = Translation.read;
    const write = Translation.write;
    const both = Translation.both;
    const event_time = @offsetOf(VideoEvent, "time");
    break :blk [_]Translation{
        // SIOCGSTAMP, SIOCGSTAMPNS
        read(ior(0x89, 6, 16), 0x8906, plain_pair),
        read(ior(0x89, 7, 16), 0x8907, plain_pair),
        // SNDRV_TIMER_IOCTL_STATUS
        read(ior('T', 0x14, 96), ior('T', 0x14, 88), .{ .size = 88, .times = &.{ 0, 4 }, .aligned = false }),
        // SNDRV_PCM_IOCTL_STATUS and its _EXT
        read(ior('A', 0x20, 128), ior('A', 0x20, 108), sound_status),
        both(iowr('A', 0x24, 128), iowr('A', 0x24, 108), sound_status),
        // SNDRV_RAWMIDI_IOCTL_STATUS
        both(iowr('W', 0x20, 48), iowr('W', 0x20, 36), .{ .size = 36, .times = &.{ 4, 8 } }),
        // SNDRV_PCM_IOCTL_SYNC_PTR
        .{ .new = iowr('A', 0x23, 136), .old = iowr('A', 0x23, 132), .writes = true, .reads = true, .layout = .sync_ptr },
        // VIDIOC_QUERYBUF, VIDIOC_QBUF, VIDIOC_DQBUF, VIDIOC_PREPARE_BUF
        both(iowr('V', 9, grown(68)), iowr('V', 9, 68), video_buffer),
        both(iowr('V', 15, grown(68)), iowr('V', 15, 68), video_buffer),
        both(iowr('V', 17, grown(68)), iowr('V', 17, 68), video_buffer),
        both(iowr('V', 93, grown(68)), iowr('V', 93, 68), video_buffer),
        // VIDIOC_DQEVENT
        read(ior('V', 89, grown(120)), ior('V', 89, @sizeOf(VideoEvent)), .{
            .size = @sizeOf(VideoEvent),
            .times = &.{ event_time, event_time + 4 },
            .aligned = false,
        }),
        // VIDIOC_OMAP3ISP_STAT_REQ
        both(iowr('V', 198, 32), iowr('V', 198, 24), .{ .size = 22, .times = &.{ 0, 4 }, .aligned = false }),
        // PPPIOCGIDLE
        read(ior('t', 63, 16), ior('t', 63, 8), plain_pair),
        // PPGETTIME, PPSETTIME
        read(ior('p', 0x95, 16), ior('p', 0x95, 8), plain_pair),
        write(iow('p', 0x96, 16), iow('p', 0x96, 8), plain_pair),
        // LPSETTIMEOUT
        write(iow(0x6, 0xf, 16), 0x060f, plain_pair),
    };
};

test Layout {
    var new: [32]u8 align(8) = @splat(0);
    var old: [20]u8 align(8) = undefined;
    for (&old, 0..) |*byte, i| byte.* = @intCast(i + 1);
    @as(*align(4) i32, @ptrCast(old[4..8])).* = -7;
    const layout: Layout = .{ .size = 16, .times = &.{ 4, 8 } };
    layout.convert(&old, &new, .to_new);
    try std.testing.expectEqualSlices(u8, old[0..4], new[0..4]);
    try std.testing.expectEqual(-7, @as(*i64, @ptrCast(new[8..16])).*);
    try std.testing.expectEqualSlices(u8, old[12..16], new[24..28]);

    var again: [16]u8 align(8) = @splat(0);
    layout.convert(&again, &new, .to_old);
    try std.testing.expectEqualSlices(u8, old[0..16], &again);
}
