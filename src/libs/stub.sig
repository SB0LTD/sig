//! The shared objects that stand in for the C library of the target while linking (glibc and the
//! BSDs), written directly from the description that would otherwise go through an assembler and a
//! linker. See `src/archive/elf_stub.sig` in zpm.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Cache = std.Build.Cache;
const build_options = @import("build_options");

const Compilation = @import("../Compilation.sig");
const archive = @import("../link/archive.sig");

/// Whether to write the files directly. `SIG_LIBC_STUBS=sig` asks for it in a compiler that also
/// has LLVM.
pub fn direct(comp: *const Compilation) bool {
    if (!archive.have) return false;
    if (!build_options.have_llvm or !comp.config.use_lib_llvm) return true;
    return std.mem.eql(u8, comp.environ_map.get("SIG_LIBC_STUBS") orelse "", "sig");
}

/// Whether the shared objects can be made in one way or the other.
pub fn available(comp: *const Compilation) bool {
    return direct(comp) or Compilation.canCompileC(comp.getTarget());
}

/// `e_flags` that other linkers compare before they accept the file; null if we do not know them.
fn elfFlags(target: *const std.Target) ?u32 {
    return switch (target.cpu.arch) {
        .aarch64, .aarch64be, .x86, .x86_64, .s390x, .powerpc, .powerpcle, .sparc, .sparc64 => 0,
        .arm, .armeb, .thumb, .thumbeb => 0x0500_0000 | @as(u32, if (isSoftFloat(target.abi)) 0x200 else 0x400),
        // ELFv2
        .powerpc64, .powerpc64le => 2,
        .riscv32, .riscv64 => flags: {
            const float: u32 = if (target.cpu.has(.riscv, .d))
                0x4
            else if (target.cpu.has(.riscv, .f))
                0x2
            else
                0;
            break :flags if (isSoftFloat(target.abi)) 0 else float;
        },
        // Version 1 of the object format, and the float ABI.
        .loongarch64 => 0x40 | @as(u32, if (isSoftFloat(target.abi))
            1
        else if (target.abi == .gnuf32 or target.abi == .muslf32 or target.abi == .f32)
            2
        else
            3),
        else => null,
    };
}

fn isSoftFloat(abi: std.Target.Abi) bool {
    return std.mem.endsWith(u8, @tagName(abi), "sf");
}

/// Writes `basename` in `dir` from `asm_basename` and, if the library has symbol versions, the
/// version script `map_basename`, both in the same directory.
pub fn build(
    comp: *Compilation,
    arena: Allocator,
    dir: Cache.Directory,
    asm_basename: []const u8,
    map_basename: ?[]const u8,
    basename: []const u8,
    soname: []const u8,
    misc_task: Compilation.MiscTask,
) !void {
    if (!archive.have) unreachable;
    const elf_stub = archive.lib.elf_stub;
    const io = comp.io;
    const target = comp.getTarget();

    const flags = elfFlags(target) orelse {
        comp.lockAndSetMiscFailure(misc_task, "stub libraries for {t} need a compiler built with LLVM", .{target.cpu.arch});
        return error.AlreadyReported;
    };

    const text = try dir.handle.readFileAlloc(io, asm_basename, arena, .unlimited);

    var versions: std.ArrayList([]const u8) = .empty;
    if (map_basename) |name| {
        // Every line is `NAME { };`.
        const map = try dir.handle.readFileAlloc(io, name, arena, .unlimited);
        var lines = std.mem.tokenizeScalar(u8, map, '\n');
        while (lines.next()) |line| {
            const end = std.mem.findScalar(u8, line, ' ') orelse line.len;
            try versions.append(arena, line[0..end]);
        }
    }

    const symbols = try arena.alloc(elf_stub.Symbol, elf_stub.countSymbols(text));
    const options: elf_stub.Options = .{
        .class = if (target.ptrBitWidth() == 64) .elf64 else .elf32,
        .endian = target.cpu.arch.endian(),
        .machine = @backingInt(target.toElfMachine()),
        .flags = flags,
        .soname = soname,
        .versions = versions.items,
        .symbols = elf_stub.parse(text, versions.items, symbols) catch |err|
            return fail(comp, misc_task, basename, err),
    };
    const size = elf_stub.size(options) catch |err| return fail(comp, misc_task, basename, err);
    const buf = try arena.alloc(u8, std.math.cast(usize, size) orelse return error.OutOfMemory);
    const file = elf_stub.write(options, buf) catch |err| return fail(comp, misc_task, basename, err);
    try dir.handle.writeFile(io, .{ .sub_path = basename, .data = file });
}

fn fail(
    comp: *Compilation,
    misc_task: Compilation.MiscTask,
    basename: []const u8,
    err: anyerror,
) error{AlreadyReported} {
    comp.lockAndSetMiscFailure(misc_task, "unable to write the stub library {s}: {t}", .{ basename, err });
    return error.AlreadyReported;
}
