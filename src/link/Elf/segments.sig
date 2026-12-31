//! Which output sections belong to which program header, apart from `PT_LOAD`.

pub const PT_ARM_EXIDX: elf.PT = @fromBackingInt(@intCast(0x70000001));

/// Program headers of OpenBSD that describe one section each. The kernel fills the random data that
/// the stack protector and retguard use, and reads the table of system call sites.
pub const openbsd = struct {
    pub const PT_MUTABLE: elf.PT = @fromBackingInt(@intCast(0x65a3dbe5));
    pub const PT_RANDOMIZE: elf.PT = @fromBackingInt(@intCast(0x65a3dbe6));
    pub const PT_NOBTCFI: elf.PT = @fromBackingInt(@intCast(0x65a3dbe8));
    pub const PT_SYSCALLS: elf.PT = @fromBackingInt(@intCast(0x65a3dbe9));

    /// OpenBSD ends a program whose indirect branches arrive at something else than `endbr64` or
    /// `bti`, unless the file has `PT_NOBTCFI`. Our code generators do not write these instructions.
    pub fn needsNoBtcfi(target: *const std.Target) bool {
        return target.os.tag == .openbsd and switch (target.cpu.arch) {
            .x86_64, .aarch64 => true,
            else => false,
        };
    }
};

/// True for sections that only the dynamic linker writes to: they become read-only once the program
/// is relocated. `.got.plt` is one of them only if all functions are bound at startup.
pub fn isRelro(shdr: elf.Elf64.Shdr, name: []const u8, bind_now: bool) bool {
    const shf = shdr.flags.shf;
    if (!shf.ALLOC or !shf.WRITE or shf.EXECINSTR) return false;
    if (shf.TLS) return true;
    switch (shdr.type) {
        .INIT_ARRAY, .FINI_ARRAY, .PREINIT_ARRAY, .DYNAMIC => return true,
        .NOBITS => return false,
        else => {},
    }
    if (mem.eql(u8, name, ".got.plt")) return bind_now;
    return isRelroName(name);
}

/// Position of a writable section with contents within its segment: first everything that becomes
/// read-only, then `.got.plt`, then ordinary data.
pub fn writableRank(name: []const u8) u2 {
    if (mem.eql(u8, name, ".got.plt")) return 1;
    return if (isRelroName(name)) 0 else 2;
}

fn isRelroName(name: []const u8) bool {
    for ([_][]const u8{
        ".got",   ".dynamic", ".data.rel.ro", ".ctors",     ".dtors",      ".jcr",
        ".toc",   ".eh_frame", ".init_array", ".fini_array", ".preinit_array",
        // The kernel fills it before the program starts.
        ".openbsd.randomdata",
    }) |relro_name| {
        if (mem.eql(u8, name, relro_name)) return true;
    }
    return false;
}

test isRelro {
    const data: elf.Elf64.Shdr = .{
        .name = 0,
        .type = .PROGBITS,
        .flags = .{ .shf = .{ .ALLOC = true, .WRITE = true } },
        .addr = 0,
        .offset = 0,
        .size = 0,
        .link = 0,
        .info = 0,
        .addralign = 1,
        .entsize = 0,
    };
    try std.testing.expect(isRelro(data, ".got", false));
    try std.testing.expect(!isRelro(data, ".got.plt", false));
    try std.testing.expect(isRelro(data, ".got.plt", true));
    try std.testing.expect(!isRelro(data, ".data", true));
    var tdata = data;
    tdata.flags.shf.TLS = true;
    try std.testing.expect(isRelro(tdata, ".tdata", false));
    var rodata = data;
    rodata.flags.shf.WRITE = false;
    try std.testing.expect(!isRelro(rodata, ".got", false));
}

test writableRank {
    try std.testing.expect(writableRank(".data.rel.ro") < writableRank(".got.plt"));
    try std.testing.expect(writableRank(".got.plt") < writableRank(".data"));
}

const std = @import("std");
const elf = std.elf;
const mem = std.mem;
