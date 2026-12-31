//! 32-bit ARM with the most significant byte first, for `Elf2.sig`. In a program only the data is
//! in that order (BE8 of "ELF for the Arm Architecture"); objects have their instructions in it as
//! well. Symbols of the objects say which bytes are instructions.

const std = @import("std");

/// The flag of a program or library whose instructions have the least significant byte first.
pub const be8 = 0x0080_0000;

pub const Kind = enum {
    arm,
    thumb,
    data,

    /// The name of its symbols.
    pub fn symbol(k: Kind) []const u8 {
        return switch (k) {
            .arm => "$a",
            .thumb => "$t",
            .data => "$d",
        };
    }
};

/// From here up to the next one the section has this.
pub const Mark = struct {
    at: u64,
    kind: Kind,

    fn lessThan(_: void, a: Mark, b: Mark) bool {
        return a.at < b.at;
    }
};

/// What a local symbol with this name says about the bytes behind it: `$a`, or `$a.` and anything.
pub fn mark(name: []const u8) ?Kind {
    if (name.len < 2 or name[0] != '$' or (name.len > 2 and name[2] != '.')) return null;
    return switch (name[1]) {
        'a' => .arm,
        't' => .thumb,
        'd' => .data,
        else => null,
    };
}

/// Turns the instructions in `code`. The bytes before the first mark are padding or data.
pub fn turn(code: []u8, marks: []Mark) void {
    std.mem.sort(Mark, marks, {}, Mark.lessThan);
    for (marks, 0..) |m, i| {
        const size: usize = switch (m.kind) {
            .arm => 4,
            .thumb => 2,
            .data => continue,
        };
        const end: usize = @intCast(@min(code.len, if (i + 1 < marks.len) marks[i + 1].at else code.len));
        var at: usize = @intCast(@min(code.len, m.at));
        while (at + size <= end) : (at += size) std.mem.reverse(u8, code[at..][0..size]);
    }
}

const testing = std.testing;

test "what the bytes of a section are" {
    try testing.expectEqual(Kind.arm, mark("$a").?);
    try testing.expectEqual(Kind.thumb, mark("$t.12").?);
    try testing.expectEqual(Kind.data, mark("$d").?);
    try testing.expectEqual(null, mark("$data"));
    try testing.expectEqual(null, mark("a"));

    var code = [_]u8{ 0xe1, 0x2f, 0xff, 0x1e, 1, 2, 3, 4, 0x47, 0x70, 0xbf, 0x00 };
    var marks = [_]Mark{ .{ .at = 8, .kind = .thumb }, .{ .at = 0, .kind = .arm }, .{ .at = 4, .kind = .data } };
    turn(&code, &marks);
    try testing.expectEqualSlices(u8, &.{ 0x1e, 0xff, 0x2f, 0xe1, 1, 2, 3, 4, 0x70, 0x47, 0x00, 0xbf }, &code);
}
