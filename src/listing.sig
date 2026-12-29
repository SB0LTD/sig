//! `-femit-asm` for the self-hosted backends: a listing of the machine code in the file the linker
//! has written, with the names of functions and of what the relocations refer to.
//!
//! It is made to be read. It says what every instruction is where the decoder of the architecture
//! knows it, and gives the bytes where it does not, so that nothing is left out.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const aarch64 = @import("codegen/aarch64.sig");
const X86Disassembler = @import("codegen/x86_64/Disassembler.sig");
const instructionLength = @import("codegen/x86_64/length.sig").instructionLength;

pub const Error = error{
    /// Neither ELF, Mach-O (64-bit) nor COFF.
    UnknownFormat,
    /// The file ends early or refers to something outside of itself.
    InvalidObject,
};

const Function = struct {
    /// Offset in the section.
    start: u64,
    /// 0: up to the next one.
    size: u64,
    name: []const u8,

    fn lessThan(_: void, a: Function, b: Function) bool {
        return if (a.start != b.start) a.start < b.start else std.mem.lessThan(u8, a.name, b.name);
    }
};

const Reloc = struct {
    offset: u64,
    name: []const u8,
    addend: i64,

    fn lessThan(_: void, a: Reloc, b: Reloc) bool {
        return a.offset < b.offset;
    }
};

const Section = struct {
    name: []const u8,
    addr: u64,
    code: []const u8,
    functions: std.ArrayList(Function) = .empty,
    relocs: std.ArrayList(Reloc) = .empty,
};

pub fn supports(arch: std.Target.Cpu.Arch) bool {
    return switch (arch) {
        .aarch64, .aarch64be, .x86_64 => true,
        else => false,
    };
}

/// Writes the listing of `object`, whose machine code is for `arch`.
pub fn write(
    arena: Allocator,
    arch: std.Target.Cpu.Arch,
    object: []const u8,
    w: *Io.Writer,
) (Error || Allocator.Error || Io.Writer.Error)!void {
    std.safety.assert(supports(arch));
    const sections = try read(arena, object);
    for (sections) |*section| {
        std.mem.sort(Function, section.functions.items, {}, Function.lessThan);
        std.mem.sort(Reloc, section.relocs.items, {}, Reloc.lessThan);
        try w.print("\t.section {s}\n", .{section.name});
        var printer: Printer = .{ .section = section, .w = w };
        try printer.run(arch);
        try w.writeByte('\n');
    }
}

const Printer = struct {
    section: *const Section,
    w: *Io.Writer,
    next_reloc: usize = 0,

    fn run(p: *Printer, arch: std.Target.Cpu.Arch) Io.Writer.Error!void {
        const code = p.section.code;
        const functions = p.section.functions.items;
        var pos: u64 = 0;
        var i: usize = 0;
        while (pos < code.len) {
            while (i < functions.len and functions[i].start <= pos) : (i += 1) {
                try p.w.print("\n{s}:\n", .{functions[i].name});
            }
            const end = if (i < functions.len) @min(functions[i].start, code.len) else code.len;
            switch (arch) {
                .x86_64 => try p.x86(@intCast(pos), @intCast(end)),
                else => try p.arm64(@intCast(pos), @intCast(end)),
            }
            pos = end;
        }
    }

    fn x86(p: *Printer, start: usize, end: usize) Io.Writer.Error!void {
        const code = p.section.code[0..end];
        var pos = start;
        while (pos < end) {
            const len = instructionLength(code[pos..]) orelse {
                // Data between functions, or something that is no code at all.
                try p.bytes(pos, end);
                return;
            };
            const inst = code[pos..][0..len];
            try p.w.writeByte('\t');
            if (decodeX86(inst)) |decoded|
                try p.w.print("{f}", .{decoded})
            else
                try p.byteList(inst);
            try p.comment(pos, len, x86Target(inst, pos));
            pos += len;
        }
    }

    fn arm64(p: *Printer, start: usize, end: usize) Io.Writer.Error!void {
        const code = p.section.code;
        const dis: aarch64.Disassemble = .{ .mnemonic_operands_separator = "\t" };
        var pos = start;
        while (pos + 4 <= end) : (pos += 4) {
            const word = std.mem.readInt(u32, code[pos..][0..4], .little);
            try p.w.writeByte('\t');
            try dis.printInstruction(@bitCast(word), p.w);
            // `b` and `bl`
            const target: ?u64 = if (word & 0x7c00_0000 == 0x1400_0000)
                @as(u64, pos) +% @as(u64, @bitCast(@as(i64, @as(i28, @bitCast(@as(u28, @truncate(word << 2)))))))
            else
                null;
            try p.comment(pos, 4, target);
        }
        if (pos < end) try p.bytes(pos, end);
    }

    fn bytes(p: *Printer, start: usize, end: usize) Io.Writer.Error!void {
        var pos = start;
        while (pos < end) {
            const len = @min(8, end - pos);
            try p.w.writeByte('\t');
            try p.byteList(p.section.code[pos..][0..len]);
            try p.comment(pos, len, null);
            pos += len;
        }
    }

    fn byteList(p: *Printer, list: []const u8) Io.Writer.Error!void {
        try p.w.writeAll(".byte ");
        for (list, 0..) |byte, i| {
            if (i != 0) try p.w.writeAll(", ");
            try p.w.print("0x{x:0>2}", .{byte});
        }
    }

    /// The address, what a branch goes to, and what the relocations put into the instruction.
    fn comment(p: *Printer, pos: usize, len: usize, target: ?u64) Io.Writer.Error!void {
        try p.w.print("\t// {x}", .{p.section.addr + pos});

        const relocs = p.section.relocs.items;
        while (p.next_reloc < relocs.len and relocs[p.next_reloc].offset < pos) p.next_reloc += 1;
        var relocated = false;
        while (p.next_reloc < relocs.len and relocs[p.next_reloc].offset < pos + len) : (p.next_reloc += 1) {
            const reloc = relocs[p.next_reloc];
            relocated = true;
            try p.w.print(" {s}", .{reloc.name});
            if (reloc.addend != 0) try p.w.print("{c}0x{x}", .{
                @as(u8, if (reloc.addend < 0) '-' else '+'), @abs(reloc.addend),
            });
        }
        // Before linking the displacement in the code is only part of the target.
        if (!relocated) if (target) |offset| {
            if (offset < p.section.code.len) {
                if (p.functionAt(offset)) |function| {
                    try p.w.print(" {s}", .{function.name});
                    if (offset != function.start) try p.w.print("+0x{x}", .{offset - function.start});
                } else try p.w.print(" {x}", .{p.section.addr + offset});
            } else try p.w.print(" {x}", .{p.section.addr +% offset});
        };
        try p.w.writeByte('\n');
    }

    fn functionAt(p: *const Printer, offset: u64) ?Function {
        const functions = p.section.functions.items;
        var low: usize = 0;
        var high = functions.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (functions[mid].start <= offset) low = mid + 1 else high = mid;
        }
        if (low == 0) return null;
        const function = functions[low - 1];
        if (function.size != 0 and offset - function.start >= function.size) return null;
        return function;
    }
};

const X86Instruction = @import("codegen/x86_64/encoder.sig").Instruction;

/// Null if the decoder does not know the instruction, or does not know all of it.
fn decodeX86(inst: []const u8) ?X86Instruction {
    // It ignores what these prefixes change.
    for (inst) |byte| switch (byte) {
        0xf0, 0xf2, 0xf3, 0x2e, 0x36, 0x3e, 0x26, 0x64, 0x65, 0x67 => return null,
        0x66 => {},
        else => break,
    };
    var dis: X86Disassembler = .init(inst);
    const decoded = (dis.next() catch return null) orelse return null;
    return if (dis.pos == inst.len) decoded else null;
}

/// Where a direct branch at `pos` goes, as an offset in the section.
fn x86Target(inst: []const u8, pos: usize) ?u64 {
    var i: usize = 0;
    while (i < inst.len) : (i += 1) switch (inst[i]) {
        0xf2, 0x2e, 0x3e => {},
        else => break,
    };
    const rest = inst[i..];
    if (rest.len == 0) return null;
    const near = rest[0] == 0xe8 or rest[0] == 0xe9 or
        (rest.len > 1 and rest[0] == 0x0f and rest[1] & 0xf0 == 0x80);
    const short = rest[0] == 0xeb or rest[0] & 0xf0 == 0x70;
    const displacement: i64 = if (near and rest.len >= 5)
        std.mem.readInt(i32, inst[inst.len - 4 ..][0..4], .little)
    else if (short)
        @as(i8, @bitCast(inst[inst.len - 1]))
    else
        return null;
    return @as(u64, pos + inst.len) +% @as(u64, @bitCast(displacement));
}

fn read(arena: Allocator, object: []const u8) (Error || Allocator.Error)![]Section {
    if (std.mem.startsWith(u8, object, "\x7fELF")) return readElf(arena, object);
    if (object.len >= 4 and std.mem.readInt(u32, object[0..4], .little) == 0xfeedfacf) return readMachO(arena, object);
    if (std.mem.startsWith(u8, object, "MZ")) {
        const f: File = .{ .data = object, .endian = .little };
        const pe = try f.int(u32, 0x3c);
        if (!std.mem.eql(u8, try f.slice(pe, 4), "PE\x00\x00")) return error.UnknownFormat;
        return readCoff(arena, object, @as(u64, pe) + 4, true);
    }
    if (object.len >= 20) switch (std.mem.readInt(u16, object[0..2], .little)) {
        0x8664, 0xaa64, 0xa641 => return readCoff(arena, object, 0, false),
        else => {},
    };
    return error.UnknownFormat;
}

const File = struct {
    data: []const u8,
    endian: std.lang.Endian,

    fn slice(f: File, off: u64, len: u64) error{InvalidObject}![]const u8 {
        if (off > f.data.len or len > f.data.len - off) return error.InvalidObject;
        return f.data[@intCast(off)..][0..@intCast(len)];
    }

    fn int(f: File, comptime T: type, off: u64) error{InvalidObject}!T {
        const n = @divExact(@bitSizeOf(T), 8);
        return std.mem.readInt(T, (try f.slice(off, n))[0..n], f.endian);
    }

    fn string(f: File, off: u64) error{InvalidObject}![]const u8 {
        if (off > f.data.len) return error.InvalidObject;
        const rest = f.data[@intCast(off)..];
        return rest[0 .. std.mem.findScalar(u8, rest, 0) orelse return error.InvalidObject];
    }
};

fn readElf(arena: Allocator, object: []const u8) (Error || Allocator.Error)![]Section {
    if (object.len < 52) return error.InvalidObject;
    const f: File = .{ .data = object, .endian = if (object[5] == 2) .big else .little };
    if (object[4] != 2) return error.UnknownFormat;

    const Header = struct {
        name: u32,
        kind: u32,
        flags: u64,
        addr: u64,
        off: u64,
        size: u64,
        link: u32,
        info: u32,

        fn get(file: File, table: u64, i: u64) error{InvalidObject}!@This() {
            const at = std.math.add(u64, table, i * 64) catch return error.InvalidObject;
            _ = try file.slice(at, 64);
            return .{
                .name = try file.int(u32, at),
                .kind = try file.int(u32, at + 4),
                .flags = try file.int(u64, at + 8),
                .addr = try file.int(u64, at + 16),
                .off = try file.int(u64, at + 24),
                .size = try file.int(u64, at + 32),
                .link = try file.int(u32, at + 40),
                .info = try file.int(u32, at + 44),
            };
        }
    };

    const table = try f.int(u64, 40);
    if (table == 0) return &.{};
    var count: u64 = try f.int(u16, 60);
    if (count == 0) count = (try Header.get(f, table, 0)).size;
    var names: u64 = try f.int(u16, 62);
    if (names == 0xffff) names = (try Header.get(f, table, 0)).link;
    if (count > object.len / 64) return error.InvalidObject;
    const name_table = try Header.get(f, table, names);

    var sections: std.ArrayList(Section) = .empty;
    // Which of `sections` a section of the file is.
    const indexes = try arena.alloc(?usize, @intCast(count));
    var symbols: ?Header = null;
    for (indexes, 0..) |*index, i| {
        index.* = null;
        const header = try Header.get(f, table, i);
        if (header.kind == 2) symbols = header; // SHT_SYMTAB
        // SHT_PROGBITS with SHF_ALLOC and SHF_EXECINSTR
        if (header.kind != 1 or header.flags & 6 != 6 or header.size == 0) continue;
        index.* = sections.items.len;
        try sections.append(arena, .{
            .name = try f.string(name_table.off +| header.name),
            .addr = header.addr,
            .code = try f.slice(header.off, header.size),
        });
    }

    const symtab = symbols orelse return sections.items;
    const strings = (try Header.get(f, table, symtab.link)).off;
    const symbol_count = symtab.size / 24;
    _ = try f.slice(symtab.off, symtab.size);
    for (1..@intCast(@max(symbol_count, 1))) |i| {
        const at = symtab.off + i * 24;
        const kind = (try f.int(u8, at + 4)) & 0xf;
        const section = try f.int(u16, at + 6);
        if (section == 0 or section >= count) continue;
        const target = &sections.items[indexes[section] orelse continue];
        // Functions, and labels without a type that are visible to other files.
        const global = (try f.int(u8, at + 4)) >> 4 != 0;
        if (kind != 2 and kind != 10 and !(kind == 0 and global)) continue;
        const start = (try f.int(u64, at + 8)) -% target.addr;
        if (start >= target.code.len) continue;
        try target.functions.append(arena, .{
            .start = start,
            .size = try f.int(u64, at + 16),
            .name = try f.string(strings +| try f.int(u32, at)),
        });
    }

    for (0..@intCast(count)) |i| {
        const header = try Header.get(f, table, i);
        // SHT_RELA; `info` is no section in the relocations of the dynamic linker.
        if (header.kind != 4 or header.info == 0 or header.info >= count or header.flags & 2 != 0) continue;
        const target = &sections.items[indexes[header.info] orelse continue];
        _ = try f.slice(header.off, header.size);
        for (0..@intCast(header.size / 24)) |j| {
            const at = header.off + j * 24;
            const symbol = (try f.int(u64, at + 8)) >> 32;
            if (symbol >= symbol_count) return error.InvalidObject;
            const entry = symtab.off + symbol * 24;
            var name = try f.string(strings +| try f.int(u32, entry));
            const section = try f.int(u16, entry + 6);
            if (name.len == 0 and section < count) {
                // The symbol of a section has no name of its own.
                name = try f.string(name_table.off +| (try Header.get(f, table, section)).name);
            }
            try target.relocs.append(arena, .{
                .offset = (try f.int(u64, at)) -% target.addr,
                .name = name,
                .addend = try f.int(i64, at + 16),
            });
        }
    }
    return sections.items;
}

fn readMachO(arena: Allocator, object: []const u8) (Error || Allocator.Error)![]Section {
    const f: File = .{ .data = object, .endian = .little };
    const command_count = try f.int(u32, 16);

    var sections: std.ArrayList(Section) = .empty;
    var indexes: std.ArrayList(?usize) = .empty;
    const Relocs = struct { section: usize, off: u64, count: u32 };
    var relocs: std.ArrayList(Relocs) = .empty;
    var symbols: u64 = 0;
    var symbol_count: u32 = 0;
    var strings: u64 = 0;

    var at: u64 = 32;
    for (0..command_count) |_| {
        const command = try f.int(u32, at);
        const size = try f.int(u32, at + 4);
        if (size < 8) return error.InvalidObject;
        switch (command) {
            0x19 => for (0..try f.int(u32, at + 64)) |i| { // LC_SEGMENT_64
                const section = at + 72 + i * 80;
                const flags = try f.int(u32, section + 64);
                // S_ATTR_PURE_INSTRUCTIONS or S_ATTR_SOME_INSTRUCTIONS
                const code_size = try f.int(u64, section + 40);
                if (flags & 0x8000_0400 == 0 or code_size == 0) {
                    try indexes.append(arena, null);
                    continue;
                }
                try indexes.append(arena, sections.items.len);
                try relocs.append(arena, .{
                    .section = sections.items.len,
                    .off = try f.int(u32, section + 56),
                    .count = try f.int(u32, section + 60),
                });
                try sections.append(arena, .{
                    .name = try arena.print("{s},{s}", .{
                        std.mem.sliceTo(try f.slice(section + 16, 16), 0),
                        std.mem.sliceTo(try f.slice(section, 16), 0),
                    }),
                    .addr = try f.int(u64, section + 32),
                    .code = try f.slice(try f.int(u32, section + 48), code_size),
                });
            },
            0x2 => { // LC_SYMTAB
                symbols = try f.int(u32, at + 8);
                symbol_count = try f.int(u32, at + 12);
                strings = try f.int(u32, at + 16);
            },
            else => {},
        }
        at += size;
    }

    for (0..symbol_count) |i| {
        const entry = symbols + i * 16;
        const kind = try f.int(u8, entry + 4);
        const section = try f.int(u8, entry + 5);
        // Neither a debug symbol nor one without a section.
        if (kind & 0xe0 != 0 or kind & 0x0e != 0x0e) continue;
        if (section == 0 or section > indexes.items.len) continue;
        const target = &sections.items[indexes.items[section - 1] orelse continue];
        const start = (try f.int(u64, entry + 8)) -% target.addr;
        if (start >= target.code.len) continue;
        const name = try f.string(strings + try f.int(u32, entry));
        // Local labels of the assembler.
        if (std.mem.startsWith(u8, name, "L") or std.mem.startsWith(u8, name, "ltmp")) continue;
        try target.functions.append(arena, .{ .start = start, .size = 0, .name = name });
    }

    for (relocs.items) |list| for (0..list.count) |i| {
        const entry = list.off + i * 8;
        const info = try f.int(u32, entry + 4);
        if (info & (1 << 27) == 0) continue; // it names a section only
        const symbol = info & 0xff_ffff;
        if (symbol >= symbol_count) return error.InvalidObject;
        try sections.items[list.section].relocs.append(arena, .{
            .offset = try f.int(u32, entry),
            .name = try f.string(strings + try f.int(u32, symbols + @as(u64, symbol) * 16)),
            .addend = 0,
        });
    };
    return sections.items;
}

/// `at` is where the COFF header is.
fn readCoff(arena: Allocator, object: []const u8, at: u64, image: bool) (Error || Allocator.Error)![]Section {
    const f: File = .{ .data = object, .endian = .little };
    const count = try f.int(u16, at + 2);
    const symbols: u64 = try f.int(u32, at + 8);
    const symbol_count: u32 = if (symbols == 0) 0 else try f.int(u32, at + 12);
    const table = at + 20 + try f.int(u16, at + 16);
    const strings = symbols + @as(u64, symbol_count) * 18;

    var sections: std.ArrayList(Section) = .empty;
    const indexes = try arena.alloc(?usize, count);
    for (indexes, 0..) |*index, i| {
        index.* = null;
        const header = table + i * 40;
        const raw_size = try f.int(u32, header + 16);
        const flags = try f.int(u32, header + 36);
        if (flags & 0x20 == 0 or raw_size == 0) continue; // IMAGE_SCN_CNT_CODE
        // The rest of a section in an image is padding.
        const size = if (image) @min(raw_size, try f.int(u32, header + 8)) else raw_size;
        var name: []const u8 = std.mem.sliceTo(try f.slice(header, 8), 0);
        if (name.len > 1 and name[0] == '/') {
            if (std.fmt.parseInt(u32, name[1..], 10)) |off| {
                name = try f.string(strings + off);
            } else |_| {}
        }
        index.* = sections.items.len;
        try sections.append(arena, .{
            .name = name,
            .addr = if (image) try f.int(u32, header + 12) else 0,
            .code = try f.slice(try f.int(u32, header + 20), size),
        });

        const relocs: u64 = try f.int(u32, header + 24);
        var reloc_count: u32 = try f.int(u16, header + 32);
        var first: u32 = 0;
        if (reloc_count == 0xffff and flags & 0x0100_0000 != 0) { // IMAGE_SCN_LNK_NRELOC_OVFL
            reloc_count = try f.int(u32, relocs);
            first = 1;
        }
        for (first..@max(first, reloc_count)) |j| {
            const entry = relocs + j * 10;
            const symbol = try f.int(u32, entry + 4);
            if (symbol >= symbol_count) return error.InvalidObject;
            try sections.items[index.*.?].relocs.append(arena, .{
                .offset = try f.int(u32, entry),
                .name = try coffName(f, symbols + @as(u64, symbol) * 18, strings),
                .addend = 0,
            });
        }
    }

    var i: u64 = 0;
    while (i < symbol_count) {
        const entry = symbols + i * 18;
        i += 1 + @as(u64, try f.int(u8, entry + 17));
        const section = try f.int(i16, entry + 12);
        if (section <= 0 or section > count) continue;
        const target = &sections.items[indexes[@intCast(section - 1)] orelse continue];
        const function = try f.int(u16, entry + 14) == 0x20;
        const external = try f.int(u8, entry + 16) == 2;
        if (!function and !external) continue;
        const start = try f.int(u32, entry + 8);
        if (start >= target.code.len) continue;
        try target.functions.append(arena, .{
            .start = start,
            .size = 0,
            .name = try coffName(f, entry, strings),
        });
    }
    return sections.items;
}

fn coffName(f: File, entry: u64, strings: u64) error{InvalidObject}![]const u8 {
    if (try f.int(u32, entry) == 0) return f.string(strings + try f.int(u32, entry + 4));
    return std.mem.sliceTo(try f.slice(entry, 8), 0);
}

test "a COFF object" {
    // One section with two functions, the first of which calls something outside of the file.
    var object: [20 + 40 + 7 + 10 + 3 * 18 + 4]u8 = @splat(0);
    const le = struct {
        fn put(buf: []u8, comptime T: type, off: usize, x: T) void {
            std.mem.writeInt(T, buf[off..][0..@divExact(@bitSizeOf(T), 8)], x, .little);
        }
    };
    const code = 60;
    const relocs = code + 7;
    const symbols = relocs + 10;
    le.put(&object, u16, 0, 0x8664);
    le.put(&object, u16, 2, 1);
    le.put(&object, u32, 8, symbols);
    le.put(&object, u32, 12, 3);
    object[20..][0..5].* = ".text".*;
    le.put(&object, u32, 20 + 16, 7);
    le.put(&object, u32, 20 + 20, code);
    le.put(&object, u32, 20 + 24, relocs);
    le.put(&object, u16, 20 + 32, 1);
    le.put(&object, u32, 20 + 36, 0x6000_0020);
    object[code..][0..7].* = .{ 0xe8, 0, 0, 0, 0, 0xc3, 0xc3 };
    le.put(&object, u32, relocs, 1);
    le.put(&object, u32, relocs + 4, 2);
    for ([_][]const u8{ "one", "two", "puts" }, [_]u32{ 0, 6, 0 }, [_]i16{ 1, 1, 0 }, 0..) |name, value, section, i| {
        const entry = symbols + i * 18;
        @memcpy(object[entry..][0..name.len], name);
        le.put(&object, u32, entry + 8, value);
        le.put(&object, i16, entry + 12, section);
        le.put(&object, u16, entry + 14, 0x20);
        object[entry + 16] = 2;
    }

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var out: Io.Writer.Allocating = .init(arena_state.allocator());
    try write(arena_state.allocator(), .x86_64, &object, &out.writer);
    try std.testing.expectEqualStrings(
        "\t.section .text\n" ++
            "\none:\n" ++
            "\tcall 0x0\t// 0 puts\n" ++
            "\tret\t// 5\n" ++
            "\ntwo:\n" ++
            "\tret\t// 6\n" ++
            "\n",
        out.written(),
    );
}

test "bytes for what is not decoded" {
    try std.testing.expectEqual(null, decodeX86(&.{ 0xf3, 0x0f, 0xbc, 0xc1 })); // tzcnt, not bsf
    try std.testing.expectEqual(null, decodeX86(&.{ 0xc5, 0xf8, 0x28, 0xc1 }));
    try std.testing.expectEqual(null, decodeX86(&.{ 0x64, 0x48, 0x8b, 0x00 }));
    try std.testing.expectEqual(5, x86Target(&.{ 0xeb, 0x03 }, 0).?);
    try std.testing.expectEqual(0, x86Target(&.{ 0x0f, 0x84, 0xfa, 0xff, 0xff, 0xff }, 0).?);
}
