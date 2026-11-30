//! A process with a known peak resident memory: `hog <MiB> <milliseconds>`
//! makes that many mebibytes resident and keeps them for that long. The
//! memory-budget fixture runs it as a step's child to check what `sig build`
//! measures. No allocator: the memory is a static buffer, touched page by page.
//! The buffer is barely larger than what the fixture asks for, so that the
//! peak stays close to it even where something else reads the whole image of
//! a new program (on Windows a first run was seen with every page resident).
const std = @import("std");
const sig = @import("sig");

const max_mib = 320;
const page = 4096;
var memory: [max_mib * 1024 * 1024]u8 = undefined;

fn number(text: []const u8) ?u64 {
    if (text.len == 0) return null;
    var value: u64 = 0;
    for (text) |c| {
        if (c < '0' or c > '9') return null;
        value = value * 10 + (c - '0');
    }
    return value;
}

/// Write to every page so that all of them are resident.
fn touch(len: usize, round: u8) void {
    var offset: usize = 0;
    while (offset < len) : (offset += page) {
        memory[offset] = round +% @as(u8, @truncate(offset / page));
    }
}

pub fn main(init: std.process.Init) void {
    const io: sig.io.Io = .{};
    var argv_buf: [4096]u8 = undefined;
    var args = sig.process.Argv_Iterator.init(init.minimal.args.vector, &argv_buf);
    _ = args.next() catch null;
    const mib = number((args.next() catch null) orelse "") orelse sig.process.exit(2);
    const hold_ms = number((args.next() catch null) orelse "") orelse sig.process.exit(2);
    if (mib > max_mib) sig.process.exit(2);

    const len: usize = @intCast(mib * 1024 * 1024);
    const start = sig.io.Clock.awake.now(io).nanoseconds;
    var round: u8 = 0;
    touch(len, round);
    // Keep the pages in use until the time is up.
    while (sig.io.Clock.awake.now(io).nanoseconds - start < @as(i64, @intCast(hold_ms)) * 1_000_000) {
        round +%= 1;
        touch(len, round);
    }
    sig.io.print(io, "hog: held {d} MiB for {d} ms\n", .{ mib, hold_ms });
}
