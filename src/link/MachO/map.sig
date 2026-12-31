//! The file that `-map` asks for: every section and symbol of the output with its address, size and
//! the file it comes from, in the format of Apple's linker.

const std = @import("std");
const mem = std.mem;

const File = @import("file.sig").File;
const MachO = @import("../MachO.sig");

const Entry = struct {
    address: u64,
    size: u64,
    file: usize,
    name: []const u8,

    fn lessThan(_: void, lhs: Entry, rhs: Entry) bool {
        if (lhs.address != rhs.address) return lhs.address < rhs.address;
        return mem.order(u8, lhs.name, rhs.name) == .lt;
    }
};

pub fn write(macho_file: *MachO, path: []const u8) !void {
    const io = macho_file.base.comp.io;

    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var file_writer = file.writer(io, &buffer);
    try print(macho_file, &file_writer.interface);
}

/// `--print-map`
pub fn writeToStdout(macho_file: *MachO) !void {
    var buffer: [4096]u8 = undefined;
    var file_writer = std.Io.File.stdout().writer(macho_file.base.comp.io, &buffer);
    try print(macho_file, &file_writer.interface);
}

fn print(macho_file: *MachO, w: *std.Io.Writer) !void {
    const gpa = macho_file.base.comp.gpa;

    var files: std.ArrayList(File) = .empty;
    defer files.deinit(gpa);
    if (macho_file.getInternalObject()) |obj| try files.append(gpa, obj.asFile());
    if (macho_file.getZigObject()) |zo| try files.append(gpa, zo.asFile());
    for (macho_file.objects.items) |index| try files.append(gpa, macho_file.getFile(index).?);

    try w.print("# Path: {s}\n# Arch: {s}\n# Object files:\n", .{
        macho_file.base.emit.sub_path,
        if (macho_file.getTarget().cpu.arch == .aarch64) "arm64" else "x86_64",
    });
    for (files.items, 0..) |input, number| {
        if (input == .internal) {
            try w.print("[{d: >3}] linker synthesized\n", .{number});
        } else {
            try w.print("[{d: >3}] {f}\n", .{ number, input.fmtPath() });
        }
    }

    try w.writeAll("# Sections:\n# Address\tSize    \tSegment\tSection\n");
    for (macho_file.sections.items(.header)) |header| {
        try w.print("0x{X:0>8}\t0x{X:0>8}\t{s}\t{s}\n", .{
            header.addr, header.size, header.segName(), header.sectName(),
        });
    }

    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(gpa);
    for (files.items, 0..) |input, number| {
        for (input.getSymbols(), 0..) |*sym, i| {
            const ref = input.getSymbolRef(@intCast(i), macho_file);
            if (ref.file != input.getIndex() or ref.index != i) continue;
            if (sym.flags.import or sym.flags.abs or sym.isSymbolStab(macho_file)) continue;
            const atom = sym.getAtom(macho_file) orelse continue;
            if (!atom.isAlive()) continue;
            const name = sym.getName(macho_file);
            if (name.len == 0) continue;
            try entries.append(gpa, .{
                .address = atom.getAddress(macho_file) + sym.value,
                .size = if (input == .object) sym.getSize(macho_file) else atom.size,
                .file = number,
                .name = name,
            });
        }
    }
    mem.sort(Entry, entries.items, {}, Entry.lessThan);

    try w.writeAll("# Symbols:\n# Address\tSize    \tFile  Name\n");
    for (entries.items) |entry| {
        try w.print("0x{X:0>8}\t0x{X:0>8}\t[{d: >3}] {s}\n", .{
            entry.address, entry.size, entry.file, entry.name,
        });
    }
    try w.flush();
}
