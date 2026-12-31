pub const Cie = struct {
    /// Includes 4byte size cell.
    offset: u32,
    out_offset: u32 = 0,
    size: u32,
    address_ptr_size: enum { p32, p64 } = .p64,
    lsda_size: ?enum { p32, p64 } = null,
    personality: ?Personality = null,
    file: File.Index = 0,
    alive: bool = false,

    pub fn parse(cie: *Cie, macho_file: *MachO) !void {
        const tracy = trace(@src());
        defer tracy.end();

        const data = cie.getData(macho_file);
        if (data.len < 10) return cie.unsupported(macho_file, "size");
        const aug_len = std.mem.findScalar(u8, data[9..], 0) orelse
            return cie.unsupported(macho_file, "augmentation string");
        const aug = data[9..][0..aug_len];

        // Without it, the pointers would be absolute addresses, which no compiler for Darwin makes.
        if (!std.mem.startsWith(u8, aug, "z")) return cie.unsupported(macho_file, "augmentation string");

        var reader: std.Io.Reader = .fixed(data[9 + aug.len + 1 ..]);

        _ = try reader.takeLeb128(u64); // code alignment factor
        _ = try reader.takeLeb128(u64); // data alignment factor
        _ = try reader.takeLeb128(u64); // return address register
        _ = try reader.takeLeb128(u64); // augmentation data length

        for (aug[1..]) |ch| switch (ch) {
            'R' => {
                const enc: DW.EH.PE = @bitCast(try reader.takeByte());
                if (enc.rel != .pcrel or enc.indirect) return cie.unsupported(macho_file, "pointer encoding");
                switch (enc.type) {
                    .sdata4 => cie.address_ptr_size = .p32,
                    .absptr => cie.address_ptr_size = .p64,
                    else => return cie.unsupported(macho_file, "pointer encoding"),
                }
            },
            'P' => {
                const enc: DW.EH.PE = @bitCast(try reader.takeByte());
                if (enc != @as(DW.EH.PE, .{ .type = .sdata4, .rel = .pcrel, .indirect = true })) {
                    return cie.unsupported(macho_file, "personality pointer encoding");
                }
                _ = try reader.takeInt(u32, .little); // personality pointer
            },
            'L' => {
                const enc: DW.EH.PE = @bitCast(try reader.takeByte());
                if (enc.rel != .pcrel or enc.indirect) return cie.unsupported(macho_file, "LSDA pointer encoding");
                switch (enc.type) {
                    .sdata4 => cie.lsda_size = .p32,
                    .absptr => cie.lsda_size = .p64,
                    else => return cie.unsupported(macho_file, "LSDA pointer encoding"),
                }
            },
            'S' => {}, // skip
            else => return cie.unsupported(macho_file, "augmentation string"),
        };
    }

    fn unsupported(cie: *const Cie, macho_file: *MachO, what: []const u8) error{ OutOfMemory, MalformedObject } {
        macho_file.reportParseError2(cie.file, "unsupported {s} in the CIE at offset 0x{x} of __eh_frame", .{
            what, cie.offset,
        }) catch |err| return err;
        return error.MalformedObject;
    }

    pub inline fn getSize(cie: Cie) u32 {
        return cie.size + 4;
    }

    pub fn getObject(cie: Cie, macho_file: *MachO) *Object {
        const file = macho_file.getFile(cie.file).?;
        return file.object;
    }

    pub fn getData(cie: Cie, macho_file: *MachO) []const u8 {
        const object = cie.getObject(macho_file);
        return object.eh_frame_data.items[cie.offset..][0..cie.getSize()];
    }

    pub fn getPersonality(cie: Cie, macho_file: *MachO) ?*Symbol {
        const personality = cie.personality orelse return null;
        const object = cie.getObject(macho_file);
        return object.getSymbolRef(personality.index, macho_file).getSymbol(macho_file);
    }

    pub fn eql(cie: Cie, other: Cie, macho_file: *MachO) bool {
        if (!std.mem.eql(u8, cie.getData(macho_file), other.getData(macho_file))) return false;
        if (cie.personality == null and other.personality == null) return true;
        // The indexes are those of the object that each of them is from.
        return cie.getPersonality(macho_file) == other.getPersonality(macho_file) and
            cie.getPersonality(macho_file) != null;
    }

    pub fn fmt(cie: Cie, macho_file: *MachO) std.fmt.Alt(Format, Format.default) {
        return .{ .data = .{
            .cie = cie,
            .macho_file = macho_file,
        } };
    }

    const Format = struct {
        cie: Cie,
        macho_file: *MachO,

        fn default(f: Format, w: *Writer) Writer.Error!void {
            const cie = f.cie;
            try w.print("@{x} : size({x})", .{
                cie.offset,
                cie.getSize(),
            });
            if (!cie.alive) try w.writeAll(" : [*]");
        }
    };

    pub const Index = u32;

    pub const Personality = struct {
        index: Symbol.Index = 0,
        offset: u32 = 0,
    };
};

pub const Fde = struct {
    /// Includes 4byte size cell.
    offset: u32,
    out_offset: u32 = 0,
    size: u32,
    cie: Cie.Index,
    atom: Atom.Index = 0,
    atom_offset: u32 = 0,
    pc_range: u64 = 0,
    lsda: Atom.Index = 0,
    lsda_offset: u32 = 0,
    lsda_ptr_offset: u32 = 0,
    file: File.Index = 0,
    alive: bool = true,

    pub fn parse(fde: *Fde, macho_file: *MachO) !void {
        const tracy = trace(@src());
        defer tracy.end();

        const data = fde.getData(macho_file);
        const object = fde.getObject(macho_file);
        const sect = object.sections.items(.header)[object.eh_frame_sect_index.?];

        // Associate with a CIE
        const cie_ptr = std.mem.readInt(u32, data[4..8], .little);
        const cie_offset = @as(u64, fde.offset) + 4 -% cie_ptr;
        const cie_index = for (object.cies.items, 0..) |cie, cie_index| {
            if (cie.offset == cie_offset) break @as(Cie.Index, @intCast(cie_index));
        } else null;
        if (cie_index) |cie| {
            fde.cie = cie;
        } else {
            try macho_file.reportParseError2(object.index, "no matching CIE found for FDE at offset {x}", .{
                fde.offset,
            });
            return error.MalformedObject;
        }

        const cie = fde.getCie(macho_file);
        const min_size: usize = switch (cie.address_ptr_size) {
            .p32 => 16,
            .p64 => 24,
        };
        if (data.len < min_size) {
            try macho_file.reportParseError2(object.index, "FDE at offset {x} is too small", .{fde.offset});
            return error.MalformedObject;
        }

        // Parse target atom index
        const pc_begin = switch (cie.address_ptr_size) {
            .p32 => std.mem.readInt(i32, data[8..][0..4], .little),
            .p64 => std.mem.readInt(i64, data[8..][0..8], .little),
        };
        const taddr = sect.addr +% fde.offset +% 8 +% @as(u64, @bitCast(@as(i64, pc_begin)));
        fde.atom = object.findAtom(taddr) orelse {
            try macho_file.reportParseError2(object.index, "{s},{s}: 0x{x}: invalid function reference in FDE", .{
                sect.segName(), sect.sectName(), fde.offset + 8,
            });
            return error.MalformedObject;
        };
        const atom = fde.getAtom(macho_file);
        fde.atom_offset = @intCast(taddr - atom.getInputAddress(macho_file));

        // Parse pc_range (function size)
        fde.pc_range = switch (cie.address_ptr_size) {
            .p32 => std.mem.readInt(u32, data[12..][0..4], .little),
            .p64 => std.mem.readInt(u64, data[16..][0..8], .little),
        };

        // Parse LSDA atom index if any
        if (cie.lsda_size) |lsda_size| {
            var reader: std.Io.Reader = .fixed(data);
            reader.seek = switch (cie.address_ptr_size) {
                .p32 => 16,
                .p64 => 24,
            };
            _ = try reader.takeLeb128(u64); // augmentation length
            fde.lsda_ptr_offset = @intCast(reader.seek);
            const lsda_ptr = switch (lsda_size) {
                .p32 => try reader.takeInt(i32, .little),
                .p64 => try reader.takeInt(i64, .little),
            };
            // Functions without an LSDA can have the CIE of others.
            if (lsda_ptr == 0) return;
            const lsda_addr = sect.addr +% fde.offset +% fde.lsda_ptr_offset +% @as(u64, @bitCast(@as(i64, lsda_ptr)));
            fde.lsda = object.findAtom(lsda_addr) orelse {
                try macho_file.reportParseError2(object.index, "{s},{s}: 0x{x}: invalid LSDA reference in FDE", .{
                    sect.segName(), sect.sectName(), fde.offset + fde.lsda_ptr_offset,
                });
                return error.MalformedObject;
            };
            const lsda_atom = fde.getLsdaAtom(macho_file).?;
            fde.lsda_offset = @intCast(lsda_addr - lsda_atom.getInputAddress(macho_file));
        }
    }

    pub inline fn getSize(fde: Fde) u32 {
        return fde.size + 4;
    }

    pub fn getObject(fde: Fde, macho_file: *MachO) *Object {
        const file = macho_file.getFile(fde.file).?;
        return file.object;
    }

    pub fn getData(fde: Fde, macho_file: *MachO) []const u8 {
        const object = fde.getObject(macho_file);
        return object.eh_frame_data.items[fde.offset..][0..fde.getSize()];
    }

    pub fn getCie(fde: Fde, macho_file: *MachO) *const Cie {
        const object = fde.getObject(macho_file);
        return &object.cies.items[fde.cie];
    }

    pub fn getAtom(fde: Fde, macho_file: *MachO) *Atom {
        return fde.getObject(macho_file).getAtom(fde.atom).?;
    }

    pub fn getLsdaAtom(fde: Fde, macho_file: *MachO) ?*Atom {
        return fde.getObject(macho_file).getAtom(fde.lsda);
    }

    pub fn fmt(fde: Fde, macho_file: *MachO) std.fmt.Alt(Format, Format.default) {
        return .{ .data = .{
            .fde = fde,
            .macho_file = macho_file,
        } };
    }

    const Format = struct {
        fde: Fde,
        macho_file: *MachO,

        fn default(f: Format, writer: *Writer) Writer.Error!void {
            const fde = f.fde;
            const macho_file = f.macho_file;
            try writer.print("@{x} : size({x}) : cie({d}) : {s}", .{
                fde.offset,
                fde.getSize(),
                fde.cie,
                fde.getAtom(macho_file).getName(macho_file),
            });
            if (!fde.alive) try writer.writeAll(" : [*]");
        }
    };

    pub const Index = u32;
};

pub const Iterator = struct {
    data: []const u8,
    pos: u32 = 0,

    pub const Record = struct {
        tag: enum { fde, cie },
        offset: u32,
        size: u32,
    };

    pub fn next(it: *Iterator) error{MalformedEhFrame}!?Record {
        const data = it.data[it.pos..];
        if (data.len < 4) return null;

        const size = std.mem.readInt(u32, data[0..4], .little);
        // An entry without contents ends the list.
        if (size == 0) return null;
        // This also refuses the 64-bit format, which starts with 0xffffffff.
        if (size < 4 or size > data.len - 4) return error.MalformedEhFrame;

        const id = std.mem.readInt(u32, data[4..8], .little);
        const record = Record{
            .tag = if (id == 0) .cie else .fde,
            .offset = it.pos,
            .size = size,
        };
        it.pos += size + 4;

        return record;
    }
};

test Iterator {
    const testing = std.testing;
    const cie = "\x04\x00\x00\x00\x00\x00\x00\x00";
    const fde = "\x08\x00\x00\x00\x0c\x00\x00\x00abcd";
    {
        var it: Iterator = .{ .data = cie ++ fde ++ "\x00\x00\x00\x00" ++ cie };
        try testing.expectEqual(Iterator.Record{ .tag = .cie, .offset = 0, .size = 4 }, (try it.next()).?);
        try testing.expectEqual(Iterator.Record{ .tag = .fde, .offset = 8, .size = 8 }, (try it.next()).?);
        try testing.expect(try it.next() == null);
    }
    {
        var it: Iterator = .{ .data = fde[0..10] };
        try testing.expectError(error.MalformedEhFrame, it.next());
    }
    {
        var it: Iterator = .{ .data = "\xff\xff\xff\xff\x00\x00\x00\x00" };
        try testing.expectError(error.MalformedEhFrame, it.next());
    }
}

pub fn calcSize(macho_file: *MachO) !u32 {
    const tracy = trace(@src());
    defer tracy.end();

    var offset: u32 = if (macho_file.getZigObject()) |zo| zo.unwind.allocate() else 0;

    var cies: std.ArrayList(Cie) = .empty;
    defer cies.deinit(macho_file.base.comp.gpa);

    for (macho_file.objects.items) |index| {
        const object = macho_file.getFile(index).?.object;

        outer: for (object.cies.items) |*cie| {
            for (cies.items) |other| {
                if (other.eql(cie.*, macho_file)) {
                    // We already have a CIE record that has the exact same contents, so instead of
                    // duplicating them, we mark this one dead and set its output offset to be
                    // equal to that of the alive record. This way, we won't have to rewrite
                    // Fde.cie_index field when committing the records to file.
                    cie.out_offset = other.out_offset;
                    continue :outer;
                }
            }
            cie.alive = true;
            cie.out_offset = offset;
            offset += cie.getSize();
            try cies.append(macho_file.base.comp.gpa, cie.*);
        }
    }

    for (macho_file.objects.items) |index| {
        const object = macho_file.getFile(index).?.object;
        for (object.fdes.items) |*fde| {
            if (!fde.alive) continue;
            fde.out_offset = offset;
            offset += fde.getSize();
        }
    }

    return offset;
}

pub fn calcNumRelocs(macho_file: *MachO) u32 {
    const tracy = trace(@src());
    defer tracy.end();

    var nreloc: u32 = 0;

    for (macho_file.objects.items) |index| {
        const object = macho_file.getFile(index).?.object;
        for (object.cies.items) |cie| {
            if (!cie.alive) continue;
            if (cie.getPersonality(macho_file)) |_| {
                nreloc += 1; // personality
            }
        }
    }

    return nreloc;
}

/// The entries of our own functions.
fn writeZigObject(macho_file: *MachO, buffer: []u8, section_addr: u64) void {
    const zo = macho_file.getZigObject() orelse return;
    const Context = struct {
        zo: *ZigObject,
        macho_file: *MachO,

        pub fn address(ctx: @This(), atom_index: Atom.Index) u64 {
            return ctx.zo.getAtom(atom_index).?.getAddress(ctx.macho_file);
        }
    };
    zo.unwind.write(buffer, section_addr, @as(Context, .{ .zo = zo, .macho_file = macho_file }));
}

pub fn write(macho_file: *MachO, buffer: []u8) void {
    const tracy = trace(@src());
    defer tracy.end();

    const sect = macho_file.sections.items(.header)[macho_file.eh_frame_sect_index.?];
    writeZigObject(macho_file, buffer, sect.addr);

    for (macho_file.objects.items) |index| {
        const object = macho_file.getFile(index).?.object;
        for (object.cies.items) |cie| {
            if (!cie.alive) continue;

            @memcpy(buffer[cie.out_offset..][0..cie.getSize()], cie.getData(macho_file));

            if (cie.getPersonality(macho_file)) |sym| {
                const offset = cie.out_offset + cie.personality.?.offset;
                const saddr = sect.addr + offset;
                const taddr = sym.getGotAddress(macho_file);
                std.mem.writeInt(
                    i32,
                    buffer[offset..][0..4],
                    @intCast(@as(i64, @intCast(taddr)) - @as(i64, @intCast(saddr))),
                    .little,
                );
            }
        }
    }

    for (macho_file.objects.items) |index| {
        const object = macho_file.getFile(index).?.object;
        for (object.fdes.items) |fde| {
            if (!fde.alive) continue;

            @memcpy(buffer[fde.out_offset..][0..fde.getSize()], fde.getData(macho_file));

            {
                const offset = fde.out_offset + 4;
                const value = offset - fde.getCie(macho_file).out_offset;
                std.mem.writeInt(u32, buffer[offset..][0..4], value, .little);
            }

            {
                const offset = fde.out_offset + 8;
                const saddr = sect.addr + offset;
                const taddr = fde.getAtom(macho_file).getAddress(macho_file) + fde.atom_offset;

                switch (fde.getCie(macho_file).address_ptr_size) {
                    .p32 => std.mem.writeInt(
                        i32,
                        buffer[offset..][0..4],
                        @intCast(@as(i64, @intCast(taddr)) - @as(i64, @intCast(saddr))),
                        .little,
                    ),
                    .p64 => std.mem.writeInt(
                        i64,
                        buffer[offset..][0..8],
                        @as(i64, @intCast(taddr)) - @as(i64, @intCast(saddr)),
                        .little,
                    ),
                }
            }

            if (fde.getLsdaAtom(macho_file)) |atom| {
                const offset = fde.out_offset + fde.lsda_ptr_offset;
                const saddr = sect.addr + offset;
                const taddr = atom.getAddress(macho_file) + fde.lsda_offset;
                switch (fde.getCie(macho_file).lsda_size.?) {
                    .p32 => std.mem.writeInt(
                        i32,
                        buffer[offset..][0..4],
                        @intCast(@as(i64, @intCast(taddr)) - @as(i64, @intCast(saddr))),
                        .little,
                    ),
                    .p64 => std.mem.writeInt(
                        i64,
                        buffer[offset..][0..8],
                        @as(i64, @intCast(taddr)) - @as(i64, @intCast(saddr)),
                        .little,
                    ),
                }
            }
        }
    }
}

pub fn writeRelocs(macho_file: *MachO, code: []u8, relocs: []macho.relocation_info) error{Overflow}!void {
    const tracy = trace(@src());
    defer tracy.end();

    const cpu_arch = macho_file.getTarget().cpu.arch;
    const sect = macho_file.sections.items(.header)[macho_file.eh_frame_sect_index.?];
    writeZigObject(macho_file, code, sect.addr);

    var i: usize = 0;
    for (macho_file.objects.items) |index| {
        const object = macho_file.getFile(index).?.object;
        for (object.cies.items) |cie| {
            if (!cie.alive) continue;

            @memcpy(code[cie.out_offset..][0..cie.getSize()], cie.getData(macho_file));

            if (cie.getPersonality(macho_file)) |sym| {
                const r_address = math.cast(i32, cie.out_offset + cie.personality.?.offset) orelse return error.Overflow;
                const r_symbolnum = math.cast(u24, sym.getOutputSymtabIndex(macho_file).?) orelse return error.Overflow;
                relocs[i] = .{
                    .r_address = r_address,
                    .r_symbolnum = r_symbolnum,
                    .r_length = 2,
                    .r_extern = 1,
                    .r_pcrel = 1,
                    .r_type = switch (cpu_arch) {
                        .aarch64 => @backingInt(macho.reloc_type_arm64.ARM64_RELOC_POINTER_TO_GOT),
                        .x86_64 => @backingInt(macho.reloc_type_x86_64.X86_64_RELOC_GOT),
                        else => unreachable,
                    },
                };
                i += 1;
            }
        }
    }

    for (macho_file.objects.items) |index| {
        const object = macho_file.getFile(index).?.object;
        for (object.fdes.items) |fde| {
            if (!fde.alive) continue;

            @memcpy(code[fde.out_offset..][0..fde.getSize()], fde.getData(macho_file));

            {
                const offset = fde.out_offset + 4;
                const value = offset - fde.getCie(macho_file).out_offset;
                std.mem.writeInt(u32, code[offset..][0..4], value, .little);
            }

            {
                const offset = fde.out_offset + 8;
                const saddr = sect.addr + offset;
                const taddr = fde.getAtom(macho_file).getAddress(macho_file) + fde.atom_offset;

                switch (fde.getCie(macho_file).address_ptr_size) {
                    .p32 => std.mem.writeInt(
                        i32,
                        code[offset..][0..4],
                        @intCast(@as(i64, @intCast(taddr)) - @as(i64, @intCast(saddr))),
                        .little,
                    ),
                    .p64 => std.mem.writeInt(
                        i64,
                        code[offset..][0..8],
                        @as(i64, @intCast(taddr)) - @as(i64, @intCast(saddr)),
                        .little,
                    ),
                }
            }

            if (fde.getLsdaAtom(macho_file)) |atom| {
                const offset = fde.out_offset + fde.lsda_ptr_offset;
                const saddr = sect.addr + offset;
                const taddr = atom.getAddress(macho_file) + fde.lsda_offset;
                switch (fde.getCie(macho_file).lsda_size.?) {
                    .p32 => std.mem.writeInt(
                        i32,
                        code[offset..][0..4],
                        @intCast(@as(i64, @intCast(taddr)) - @as(i64, @intCast(saddr))),
                        .little,
                    ),
                    .p64 => std.mem.writeInt(
                        i64,
                        code[offset..][0..8],
                        @as(i64, @intCast(taddr)) - @as(i64, @intCast(saddr)),
                        .little,
                    ),
                }
            }
        }
    }

    assert(relocs.len == i);
}

const assert = std.safety.assert;
const leb = std.leb;
const macho = std.macho;
const math = std.math;
const mem = std.mem;
const std = @import("std");
const trace = @import("../../tracy.sig").trace;
const Writer = std.Io.Writer;

const Allocator = std.mem.Allocator;
const Atom = @import("Atom.sig");
const DW = std.dwarf;
const File = @import("file.sig").File;
const MachO = @import("../MachO.sig");
const Object = @import("Object.sig");
const Symbol = @import("Symbol.sig");
const ZigObject = @import("ZigObject.sig");
