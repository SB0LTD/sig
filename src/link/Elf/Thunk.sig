value: i64 = 0,
output_section_index: u32 = 0,
symbols: std.array_hash_map.Auto(Elf.Ref, void) = .empty,
output_symtab_ctx: Elf.SymtabCtx = .{},

pub fn deinit(thunk: *Thunk, allocator: Allocator) void {
    thunk.symbols.deinit(allocator);
}

pub fn size(thunk: Thunk, elf_file: *Elf) usize {
    return thunk.symbols.keys().len * trampolineSize(elf_file);
}

pub fn address(thunk: Thunk, elf_file: *Elf) i64 {
    const shdr = elf_file.sections.items(.shdr)[thunk.output_section_index];
    return @as(i64, @intCast(shdr.addr)) + thunk.value;
}

pub fn targetAddress(thunk: Thunk, ref: Elf.Ref, elf_file: *Elf) i64 {
    return thunk.address(elf_file) + @as(i64, @intCast(thunk.symbols.getIndex(ref).? * trampolineSize(elf_file)));
}

pub fn write(thunk: Thunk, elf_file: *Elf, writer: anytype) !void {
    switch (elf_file.getTarget().cpu.arch) {
        .aarch64, .aarch64be => try aarch64.write(thunk, elf_file, writer),
        .arm, .thumb => {
            const kind: arm.Thunk = .of(elf_file.getTarget());
            for (thunk.symbols.keys()) |ref| {
                const sym = elf_file.symbol(ref).?;
                var code: [arm.Thunk.size(.both)]u8 = undefined;
                kind.write(
                    &code,
                    @intCast(thunk.targetAddress(ref, elf_file)),
                    try class32.wrap(Atom.armTarget(sym, elf_file, kind != .both)),
                );
                try writer.writeAll(code[0..kind.size()]);
            }
        },
        else => unreachable, // see `Elf.requiresThunks`
    }
}

/// How far a group of code may stretch before its thunk. The branch with the shortest range has to
/// reach over the group and the thunk.
pub fn maxDistance(cpu_arch: std.Target.Cpu.Arch) i64 {
    return switch (cpu_arch) {
        .aarch64, .aarch64be => 0x500_000,
        // A conditional branch of Thumb-2 reaches 1 MiB.
        .arm, .thumb => 0xc0000,
        else => unreachable, // see `Elf.requiresThunks`
    };
}

/// Whether `rel` is a branch that does not reach `target`. Needs final addresses. `value`: the target's
/// address if the symbol does not have it.
pub fn isNeeded(elf_file: *Elf, atom: *const Atom, rel: elf.Elf64.Rela, target: *const Symbol, value: ?i64) bool {
    const from = atom.address(elf_file) + @as(i64, @intCast(rel.offset));
    switch (elf_file.getTarget().cpu.arch) {
        .aarch64, .aarch64be => {
            const r_type: elf.R_AARCH64 = @fromBackingInt(@intCast(rel.info.type));
            if (r_type != .CALL26 and r_type != .JUMP26) return false;
            // A thunk is for a symbol, not for a place near it.
            if (rel.addend != 0) return false;
            return math.cast(i28, (value orelse target.address(.{}, elf_file)) - from) == null;
        },
        .arm, .thumb => {
            const r_type: elf.R_ARM = @fromBackingInt(@intCast(rel.info.type));
            if (arm.scan(r_type) != .plt or rel.addend != arm.branchAddend(r_type)) return false;
            const to = value orelse Atom.armTarget(target, elf_file, arm.fromThumb(r_type));
            return !arm.reaches(r_type, to + rel.addend, from);
        },
        else => unreachable, // see `Elf.requiresThunks`
    }
}

pub fn calcSymtabSize(thunk: *Thunk, elf_file: *Elf) void {
    thunk.output_symtab_ctx.nlocals = @as(u32, @intCast(thunk.symbols.keys().len));
    for (thunk.symbols.keys()) |ref| {
        const sym = elf_file.symbol(ref).?;
        thunk.output_symtab_ctx.strsize += @as(u32, @intCast(sym.name(elf_file).len + "$thunk".len + 1));
    }
}

pub fn writeSymtab(thunk: Thunk, elf_file: *Elf) void {
    for (thunk.symbols.keys(), thunk.output_symtab_ctx.ilocal..) |ref, ilocal| {
        const sym = elf_file.symbol(ref).?;
        const st_name = @as(u32, @intCast(elf_file.strtab.items.len));
        elf_file.strtab.appendSliceAssumeCapacity(sym.name(elf_file));
        elf_file.strtab.appendSliceAssumeCapacity("$thunk");
        elf_file.strtab.appendAssumeCapacity(0);
        elf_file.symtab.items[ilocal] = .{
            .name = st_name,
            .info = .{ .type = .FUNC, .bind = .LOCAL },
            .other = .{ .visibility = .DEFAULT },
            .shndx = @intCast(thunk.output_section_index),
            .value = @intCast(thunk.targetAddress(ref, elf_file)),
            .size = trampolineSize(elf_file),
        };
    }
}

fn trampolineSize(elf_file: *Elf) usize {
    return switch (elf_file.getTarget().cpu.arch) {
        .aarch64, .aarch64be => aarch64.trampoline_size,
        .arm, .thumb => arm.Thunk.of(elf_file.getTarget()).size(),
        else => unreachable, // see `Elf.requiresThunks`
    };
}

pub fn fmt(thunk: Thunk, elf_file: *Elf) std.fmt.Alt(Format, Format.default) {
    return .{ .data = .{
        .thunk = thunk,
        .elf_file = elf_file,
    } };
}

const Format = struct {
    thunk: Thunk,
    elf_file: *Elf,

    fn default(f: Format, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const thunk = f.thunk;
        const elf_file = f.elf_file;
        try writer.print("@{x} : size({x})\n", .{ thunk.value, thunk.size(elf_file) });
        for (thunk.symbols.keys()) |ref| {
            const sym = elf_file.symbol(ref).?;
            try writer.print("  {f} : {s} : @{x}\n", .{ ref, sym.name(elf_file), sym.value });
        }
    }
};

pub const Index = u32;

const aarch64 = struct {
    fn write(thunk: Thunk, elf_file: *Elf, writer: anytype) !void {
        dev.checkAny(&.{ .llvm_backend, .aarch64_backend });
        for (thunk.symbols.keys(), 0..) |ref, i| {
            const sym = elf_file.symbol(ref).?;
            const saddr = thunk.address(elf_file) + @as(i64, @intCast(i * trampoline_size));
            const taddr = sym.address(.{}, elf_file);
            try writer.writeInt(u32, @bitCast(
                util.encoding.Instruction.adrp(.x16, try util.calcNumberOfPages(saddr, taddr) << 12),
            ), .little);
            try writer.writeInt(u32, @bitCast(util.encoding.Instruction.add(
                .x16,
                .x16,
                .{ .immediate = @truncate(@as(u64, @bitCast(taddr))) },
            )), .little);
            try writer.writeInt(u32, @bitCast(util.encoding.Instruction.br(.x16)), .little);
        }
    }

    const trampoline_size = 3 * @sizeOf(u32);

    const util = @import("../aarch64.sig");
};

const assert = std.safety.assert;
const dev = @import("../../dev.sig");
const elf = std.elf;
const log = std.log.scoped(.link);
const math = std.math;
const mem = std.mem;
const std = @import("std");

const Allocator = mem.Allocator;
const arm = @import("arm.sig");
const class32 = @import("class32.sig");
const Atom = @import("Atom.sig");
const Elf = @import("../Elf.sig");
const Symbol = @import("Symbol.sig");

const Thunk = @This();
