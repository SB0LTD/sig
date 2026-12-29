pub const Kind = enum {
    none,
    other,
    abs,
    copy,
    rel,
    irel,
    glob_dat,
    jump_slot,
    dtpmod,
    dtpoff,
    tpoff,
    tlsdesc,
};

fn Table(comptime len: comptime_int, comptime RelType: type, comptime mapping: [len]struct { Kind, RelType }) type {
    return struct {
        fn decode(r_type: u32) Kind {
            inline for (mapping) |entry| {
                if (@backingInt(entry[1]) == r_type) return entry[0];
            }
            return .other;
        }

        fn encode(comptime kind: Kind) u32 {
            inline for (mapping) |entry| {
                if (entry[0] == kind) return @backingInt(entry[1]);
            }
            @panic("encoding .other is ambiguous");
        }
    };
}

const x86_64_relocs = Table(11, elf.R_X86_64, .{
    .{ .none, .NONE },
    .{ .abs, .@"64" },
    .{ .copy, .COPY },
    .{ .rel, .RELATIVE },
    .{ .irel, .IRELATIVE },
    .{ .glob_dat, .GLOB_DAT },
    .{ .jump_slot, .JUMP_SLOT },
    .{ .dtpmod, .DTPMOD64 },
    .{ .dtpoff, .DTPOFF64 },
    .{ .tpoff, .TPOFF64 },
    .{ .tlsdesc, .TLSDESC },
});

const aarch64_relocs = Table(11, elf.R_AARCH64, .{
    .{ .none, .NONE },
    .{ .abs, .ABS64 },
    .{ .copy, .COPY },
    .{ .rel, .RELATIVE },
    .{ .irel, .IRELATIVE },
    .{ .glob_dat, .GLOB_DAT },
    .{ .jump_slot, .JUMP_SLOT },
    .{ .dtpmod, .TLS_DTPMOD },
    .{ .dtpoff, .TLS_DTPREL },
    .{ .tpoff, .TLS_TPREL },
    .{ .tlsdesc, .TLSDESC },
});

const riscv64_relocs = Table(11, elf.R_RISCV, .{
    .{ .none, .NONE },
    .{ .abs, .@"64" },
    .{ .copy, .COPY },
    .{ .rel, .RELATIVE },
    .{ .irel, .IRELATIVE },
    .{ .glob_dat, .@"64" },
    .{ .jump_slot, .JUMP_SLOT },
    .{ .dtpmod, .TLS_DTPMOD64 },
    .{ .dtpoff, .TLS_DTPREL64 },
    .{ .tpoff, .TLS_TPREL64 },
    .{ .tlsdesc, .TLSDESC },
});

const riscv32_relocs = Table(11, elf.R_RISCV, .{
    .{ .none, .NONE },
    .{ .abs, .@"32" },
    .{ .copy, .COPY },
    .{ .rel, .RELATIVE },
    .{ .irel, .IRELATIVE },
    .{ .glob_dat, .@"32" },
    .{ .jump_slot, .JUMP_SLOT },
    .{ .dtpmod, .TLS_DTPMOD32 },
    .{ .dtpoff, .TLS_DTPREL32 },
    .{ .tpoff, .TLS_TPREL32 },
    .{ .tlsdesc, .TLSDESC },
});

const x86_relocs = Table(11, elf.R_386, .{
    .{ .none, .NONE },
    .{ .abs, .@"32" },
    .{ .copy, .COPY },
    .{ .rel, .RELATIVE },
    .{ .irel, .IRELATIVE },
    .{ .glob_dat, .GLOB_DAT },
    .{ .jump_slot, .JMP_SLOT },
    .{ .dtpmod, .TLS_DTPMOD32 },
    .{ .dtpoff, .TLS_DTPOFF32 },
    .{ .tpoff, .TLS_TPOFF },
    .{ .tlsdesc, .TLS_DESC },
});

const arm_relocs = Table(11, elf.R_ARM, .{
    .{ .none, .NONE },
    .{ .abs, .ABS32 },
    .{ .copy, .COPY },
    .{ .rel, .RELATIVE },
    .{ .irel, .IRELATIVE },
    .{ .glob_dat, .GLOB_DAT },
    .{ .jump_slot, .JUMP_SLOT },
    .{ .dtpmod, .TLS_DTPMOD32 },
    .{ .dtpoff, .TLS_DTPOFF32 },
    .{ .tpoff, .TLS_TPOFF32 },
    .{ .tlsdesc, .TLS_DESC },
});

pub fn decode(r_type: u32, cpu_arch: std.Target.Cpu.Arch) ?Kind {
    return switch (cpu_arch) {
        .x86_64 => x86_64_relocs.decode(r_type),
        .aarch64, .aarch64be => aarch64_relocs.decode(r_type),
        .riscv64, .riscv64be => riscv64_relocs.decode(r_type),
        .riscv32, .riscv32be => riscv32_relocs.decode(r_type),
        .x86 => x86_relocs.decode(r_type),
        .arm, .thumb => arm_relocs.decode(r_type),
        else => @panic("TODO unhandled cpu arch"),
    };
}

pub fn encode(comptime kind: Kind, cpu_arch: std.Target.Cpu.Arch) u32 {
    return switch (cpu_arch) {
        .x86_64 => x86_64_relocs.encode(kind),
        .aarch64, .aarch64be => aarch64_relocs.encode(kind),
        .riscv64, .riscv64be => riscv64_relocs.encode(kind),
        .riscv32, .riscv32be => riscv32_relocs.encode(kind),
        .x86 => x86_relocs.encode(kind),
        .arm, .thumb => arm_relocs.encode(kind),
        else => @panic("TODO unhandled cpu arch"),
    };
}

/// The addend that the section contents hold at the place of a relocation (`SHT_REL`).
/// null: the place is not inside them. Only for processors with `class32.hasImplicitAddends`.
pub fn implicitAddend(arch: std.Target.Cpu.Arch, r_type: u32, bytes: []const u8, at: u64) ?i64 {
    return switch (arch) {
        .x86 => x86.implicitAddend(@fromBackingInt(@intCast(r_type)), bytes, at),
        .arm, .thumb => arm.implicitAddend(@fromBackingInt(@intCast(r_type)), bytes, at),
        else => unreachable,
    };
}

/// What a relocation in `.eh_frame` of a 32-bit processor puts into four bytes. Null: not there.
pub fn ehFrame32(arch: std.Target.Cpu.Arch, r_type: u32) ?enum { none, absolute, relative } {
    switch (arch) {
        .x86 => return switch (@as(elf.R_386, @fromBackingInt(@intCast(r_type)))) {
            .NONE => .none,
            .@"32" => .absolute,
            .PC32 => .relative,
            else => null,
        },
        .arm, .thumb => return switch (@as(elf.R_ARM, @fromBackingInt(@intCast(r_type)))) {
            .NONE => .none,
            .ABS32 => .absolute,
            .REL32 => .relative,
            else => null,
        },
        else => return null,
    }
}

/// The opposite of `implicitAddend`.
pub fn writeAddend(arch: std.Target.Cpu.Arch, r_type: u32, bytes: []u8, at: usize, addend: i64) error{Overflow}!void {
    return switch (arch) {
        .x86 => x86.writeAddend(@fromBackingInt(@intCast(r_type)), bytes, at, addend),
        .arm, .thumb => arm.writeAddend(@fromBackingInt(@intCast(r_type)), bytes, at, addend),
        else => unreachable,
    };
}

pub const dwarf = struct {
    pub fn crossSectionRelocType(format: DW.Format, cpu_arch: std.Target.Cpu.Arch) u32 {
        return switch (cpu_arch) {
            .x86_64 => @backingInt(@as(elf.R_X86_64, switch (format) {
                .@"32" => .@"32",
                .@"64" => .@"64",
            })),
            .aarch64, .aarch64be => @backingInt(@as(elf.R_AARCH64, switch (format) {
                .@"32" => .ABS32,
                .@"64" => .ABS64,
            })),
            .riscv32, .riscv32be, .riscv64, .riscv64be => @backingInt(@as(elf.R_RISCV, switch (format) {
                .@"32" => .@"32",
                .@"64" => .@"64",
            })),
            // Their DWARF has the 32-bit format.
            .x86 => @backingInt(elf.R_386.@"32"),
            .arm, .thumb => @backingInt(elf.R_ARM.ABS32),
            else => @panic("TODO unhandled cpu arch"),
        };
    }

    pub fn externalRelocType(
        target: Symbol,
        source_section: Dwarf.Section.Index,
        address_size: Dwarf.AddressSize,
        cpu_arch: std.Target.Cpu.Arch,
    ) u32 {
        return switch (cpu_arch) {
            .x86_64 => @backingInt(@as(elf.R_X86_64, switch (source_section) {
                else => switch (address_size) {
                    .@"32" => if (target.flags.is_tls) .DTPOFF32 else .@"32",
                    .@"64" => if (target.flags.is_tls) .DTPOFF64 else .@"64",
                    else => unreachable,
                },
                .debug_frame => .PC32,
            })),
            .aarch64, .aarch64be => @backingInt(@as(elf.R_AARCH64, switch (source_section) {
                else => switch (address_size) {
                    .@"32" => .ABS32,
                    .@"64" => .ABS64,
                    else => unreachable,
                },
                .debug_frame => .PREL32,
            })),
            .riscv32, .riscv32be, .riscv64, .riscv64be => @backingInt(@as(elf.R_RISCV, switch (source_section) {
                else => switch (address_size) {
                    .@"32" => if (target.flags.is_tls) .TLS_DTPREL32 else .@"32",
                    .@"64" => if (target.flags.is_tls) .TLS_DTPREL64 else .@"64",
                    else => unreachable,
                },
                .debug_frame => .@"32_PCREL",
            })),
            .x86 => @backingInt(@as(elf.R_386, if (source_section == .debug_frame)
                .PC32
            else if (target.flags.is_tls)
                .TLS_LDO_32
            else
                .@"32")),
            .arm, .thumb => @backingInt(@as(elf.R_ARM, if (source_section == .debug_frame)
                .REL32
            else if (target.flags.is_tls)
                .TLS_LDO32
            else
                .ABS32)),
            else => @panic("TODO unhandled cpu arch"),
        };
    }

    const DW = std.dwarf;
};

const FormatRelocTypeCtx = struct {
    r_type: u32,
    cpu_arch: std.Target.Cpu.Arch,
};

pub fn fmtRelocType(r_type: u32, cpu_arch: std.Target.Cpu.Arch) std.fmt.Alt(FormatRelocTypeCtx, formatRelocType) {
    return .{ .data = .{
        .r_type = r_type,
        .cpu_arch = cpu_arch,
    } };
}

fn formatRelocType(ctx: FormatRelocTypeCtx, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (ctx.cpu_arch) {
        .x86_64 => try printName(elf.R_X86_64, "R_X86_64_", ctx.r_type, writer),
        .aarch64, .aarch64be => try printName(elf.R_AARCH64, "R_AARCH64_", ctx.r_type, writer),
        .riscv32, .riscv32be, .riscv64, .riscv64be => try printName(elf.R_RISCV, "R_RISCV_", ctx.r_type, writer),
        .x86 => try printName(elf.R_386, "R_386_", ctx.r_type, writer),
        .arm, .thumb => try printName(elf.R_ARM, "R_ARM_", ctx.r_type, writer),
        else => try writer.print("relocation {d}", .{ctx.r_type}),
    }
}

fn printName(comptime R: type, prefix: []const u8, r_type: u32, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    inline for (@typeInfo(R).@"enum".field_names) |name| {
        if (@backingInt(@field(R, name)) == r_type) return writer.print("{s}{s}", .{ prefix, name });
    }
    try writer.print("{s}{d}", .{ prefix, r_type });
}

test "names of relocations" {
    var buffer: [64]u8 = undefined;
    const text = try std.fmt.bufPrint(&buffer, "{f} {f}", .{ fmtRelocType(2, .x86), fmtRelocType(250, .arm) });
    try std.testing.expectEqualStrings("R_386_PC32 R_ARM_250", text);
}

const assert = std.safety.assert;
const elf = std.elf;
const std = @import("std");

const Dwarf = @import("../Dwarf.sig");
const Elf = @import("../Elf.sig");
const Symbol = @import("Symbol.sig");
const arm = @import("arm.sig");
const x86 = @import("x86.sig");
