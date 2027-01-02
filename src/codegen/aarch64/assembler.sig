//! Lines of inline assembly that `Assemble.sig` does not know, through zpm's assembler.

const std = @import("std");
const Allocator = std.mem.Allocator;

const assembler = @import("../assembler.sig");
const Assemble = @import("Assemble.sig");
const Instruction = @import("encoding.sig").Instruction;

pub const Error = assembler.Error;
pub const Message = assembler.Message;

/// Whether `text` starts with a directive that puts data between the instructions.
pub fn isData(text: []const u8) bool {
    const line = std.mem.trimStart(u8, text, " \t\r\n;");
    const end = for (line, 0..) |c, i| {
        if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_') break i;
    } else line.len;
    for ([_][]const u8{
        ".byte",  ".1byte", ".short", ".hword", ".half",   ".2byte", ".word",  ".long",
        ".int",   ".4byte", ".inst",  ".quad",  ".xword",  ".dword", ".8byte", ".octa",
        ".zero",  ".space", ".skip",  ".fill",  ".float",  ".single", ".double", ".incbin",
        ".rept",  ".irp",   ".irpc",  ".macro", ".if",     ".ifdef", ".ifndef", ".ifc",
    }) |name| if (std.ascii.eqlIgnoreCase(line[0..end], name)) return true;
    return false;
}

/// The instructions of the next line of `as`, for the caller to free, with `as` after it.
pub fn next(gpa: Allocator, as: *Assemble, std_target: *const std.Target, message: *assembler.Message) Error![]Instruction {
    const all = std.mem.span(as.source);
    const begin = all.len - std.mem.trimStart(u8, all, " \t\r\n;").len;
    // The lines that others are part of cannot be taken alone.
    const end = if (assembler.isWhole(all[begin..lineEnd(all, begin)])) all.len else lineEnd(all, begin);
    const line = all[begin..end];
    if (comptime !assembler.have) {
        message.set("unable to assemble: '{s}'", .{std.mem.trim(u8, line, &std.ascii.whitespace)});
        return error.Refused;
    } else {
        const target = assembler.targetOf(std_target) orelse {
            message.set("unable to assemble for this target", .{});
            return error.Refused;
        };
        const text = try substitute(gpa, as, line, message);
        defer gpa.free(text);
        var code = try assembler.inlined(gpa, text, &.{}, target, message);
        defer code.deinit(gpa);
        as.source = as.source[end..];
        if (code.out.sections.len == 0) return &.{};
        if (code.out.relocs.len != 0) {
            message.set("unsupported use of a symbol or label in inline assembly", .{});
            return error.Refused;
        }
        const bytes = code.out.sections[0].bytes;
        if (bytes.len % 4 != 0) {
            message.set("data in inline assembly that is not a multiple of 4 bytes in one line", .{});
            return error.Refused;
        }
        const result = try gpa.alloc(Instruction, bytes.len / 4);
        for (result, 0..) |*to, i| to.* = @bitCast(std.mem.readInt(u32, bytes[4 * i ..][0..4], .little));
        return result;
    }
}

/// All of `as` at once, as a file for ELF whatever the program becomes: the numbers of its relocations
/// are known. `big`: data has its most significant byte first. Only if `have`.
pub fn whole(gpa: Allocator, as: *const Assemble, big: bool, message: *assembler.Message) Error!assembler.Code {
    const text = try substitute(gpa, as, std.mem.span(as.source), message);
    defer gpa.free(text);
    // The unwind tables know the frame already.
    var start: usize = 0;
    while (start < text.len) {
        const end = std.mem.findScalarPos(u8, text, start, '\n') orelse text.len;
        const line = text[start..end];
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), ".cfi_")) @memset(line[0 .. std.mem.findScalar(u8, line, ';') orelse line.len], ' ');
        start = end + 1;
    }
    return assembler.inlined(gpa, text, &.{}, .{ .arch = .aarch64, .format = .elf, .big = big }, message);
}
pub const have = assembler.have;

/// Where the line of `all` with `begin` ends: at its newline or ';', but not at one in a string or
/// a comment.
fn lineEnd(all: []const u8, begin: usize) usize {
    var i = begin;
    var quoted = false;
    while (i < all.len) : (i += 1) switch (all[i]) {
        '\n' => return i,
        '"' => quoted = !quoted,
        '\\' => if (quoted) {
            i += 1;
        },
        ';' => if (!quoted) return i,
        '/' => if (!quoted and i + 1 < all.len and all[i + 1] == '/')
            return std.mem.findScalarPos(u8, all, i, '\n') orelse all.len,
        else => {},
    };
    return all.len;
}

/// `line` with the operands of `as` in place of `%[name]` and `%[name:modifier]`.
fn substitute(gpa: Allocator, as: *const Assemble, line: []const u8, message: *assembler.Message) Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    var pos: usize = 0;
    while (std.mem.findPos(u8, line, pos, "%[")) |at| {
        w.writeAll(line[pos..at]) catch return error.OutOfMemory;
        const close = std.mem.findScalarPos(u8, line, at, ']') orelse {
            message.set("']' is missing in inline assembly", .{});
            return error.Refused;
        };
        const inside = line[at + "%[".len .. close];
        const colon = std.mem.findScalar(u8, inside, ':') orelse inside.len;
        const name = inside[0..colon];
        const modifier = if (colon == inside.len) "" else inside[colon + 1 ..];
        const operand = as.operands.get(name) orelse {
            message.set("no operand '{s}' in inline assembly", .{name});
            return error.Refused;
        };
        switch (operand) {
            .register => |reg| {
                const with = if (modifier.len == 0)
                    reg
                else if (std.mem.eql(u8, modifier, "w"))
                    reg.alias.w()
                else if (std.mem.eql(u8, modifier, "x"))
                    reg.alias.x()
                else if (std.mem.eql(u8, modifier, "b"))
                    reg.alias.b()
                else if (std.mem.eql(u8, modifier, "h"))
                    reg.alias.h()
                else if (std.mem.eql(u8, modifier, "s"))
                    reg.alias.s()
                else if (std.mem.eql(u8, modifier, "d"))
                    reg.alias.d()
                else if (std.mem.eql(u8, modifier, "q"))
                    reg.alias.q()
                else if (std.mem.eql(u8, modifier, "Z"))
                    reg.alias.z()
                else
                    return badModifier(message, modifier);
                w.print("{f}", .{with.fmt()}) catch return error.OutOfMemory;
            },
            .symbol => |symbol| {
                if (modifier.len != 0) return badModifier(message, modifier);
                w.writeAll(symbol) catch return error.OutOfMemory;
            },
            .immediate => |value| {
                if (modifier.len != 0) return badModifier(message, modifier);
                w.print("{d}", .{value}) catch return error.OutOfMemory;
            },
        }
        pos = close + 1;
    }
    w.writeAll(line[pos..]) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn badModifier(message: *assembler.Message, modifier: []const u8) error{Refused} {
    message.set("invalid modifier '{s}' in inline assembly", .{modifier});
    return error.Refused;
}

test isData {
    try std.testing.expect(isData("  .inst 0xd503201f\n nop"));
    try std.testing.expect(!isData(".type f, %function"));
    try std.testing.expect(!isData("nop"));
}

test lineEnd {
    try std.testing.expectEqual(@as(usize, 3), lineEnd("nop; ret", 0));
    try std.testing.expectEqual(@as(usize, 12), lineEnd(".ascii \"a;b\"\nret", 0));
    try std.testing.expectEqual(@as(usize, 10), lineEnd("nop // a;b\nret", 0));
}

test next {
    if (comptime !assembler.have) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var as: Assemble = .{ .source = "\n smaddl %[a], w1, w2, x3\n ret", .operands = .empty };
    defer as.operands.deinit(gpa);
    try as.operands.put(gpa, "a", .{ .register = .x5 });
    var target = @import("builtin").target;
    target.cpu.arch = .aarch64;
    target.ofmt = .elf;
    var message: assembler.Message = .{};
    const got = try next(gpa, &as, &target, &message);
    defer gpa.free(got);
    try std.testing.expectEqual(@as(usize, 1), got.len);
    try std.testing.expectEqual(@as(u32, 0x9b220c25), @as(u32, @bitCast(got[0])));
    try std.testing.expectEqualStrings("\n ret", std.mem.span(as.source));
}
