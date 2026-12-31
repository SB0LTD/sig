//! Changes the part of a finished file that is not loaded: `--compress-debug-sections` and
//! `--emit-relocs`. What is loaded moves together, and the other sections follow in their order.

pub const Options = struct {
    /// Null leaves the contents as they are.
    compress: ?std.elf.COMPRESS = null,
    /// New sections. They follow all others.
    extra: []const Extra = &.{},
    /// An offset in a segment. Gets the new one.
    tracked: ?*u64 = null,
};

pub const Extra = struct {
    name: []const u8,
    header: std.elf.Elf64.Shdr,
    contents: []const u8,
};

pub const Error = Allocator.Error || std.Io.Cancelable || error{InvalidFile};

/// Returns the new file. The program headers have to be at the start or in the first segment.
pub fn run(gpa: Allocator, io: std.Io, file: []const u8, options: Options) Error![]u8 {
    if (file.len < std.elf.EI.NIDENT) return error.InvalidFile;
    const endian: std.lang.Endian = switch (file[std.elf.EI.DATA]) {
        1 => .little,
        2 => .big,
        else => return error.InvalidFile,
    };
    return switch (file[std.elf.EI.CLASS]) {
        1 => runClass(std.elf.Elf32, gpa, io, file, endian, options),
        2 => runClass(std.elf.Elf64, gpa, io, file, endian, options),
        else => error.InvalidFile,
    };
}

fn runClass(
    comptime ElfN: type,
    gpa: Allocator,
    io: std.Io,
    file: []const u8,
    endian: std.lang.Endian,
    options: Options,
) Error![]u8 {
    const is_64 = ElfN == std.elf.Elf64;
    var ehdr = try load(ElfN.Ehdr, file, 0, endian);
    const phdrs = try loadAll(ElfN.Phdr, gpa, file, ehdr.phoff, ehdr.phnum, endian);
    defer gpa.free(phdrs);
    if (ehdr.shoff == 0) return error.InvalidFile;
    const first = try load(ElfN.Shdr, file, ehdr.shoff, endian);
    const count: usize = @intCast(if (ehdr.shnum == 0) first.size else ehdr.shnum);
    const names_index: usize = if (ehdr.shstrndx == std.elf.SHN_XINDEX) first.link else ehdr.shstrndx;
    const old_shdrs = try loadAll(ElfN.Shdr, gpa, file, ehdr.shoff, count, endian);
    defer gpa.free(old_shdrs);
    if (names_index >= count) return error.InvalidFile;
    const shdrs = try gpa.alloc(ElfN.Shdr, count + options.extra.len);
    defer gpa.free(shdrs);
    @memcpy(shdrs[0..count], old_shdrs);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, file.len);

    // Loaded segments, each at an offset that has the same place in a page as before.
    const order = try gpa.alloc(usize, phdrs.len);
    defer gpa.free(order);
    var loads: usize = 0;
    for (phdrs, 0..) |*ph, i| {
        if (ph.type != .LOAD or ph.filesz == 0) continue;
        order[loads] = i;
        loads += 1;
    }
    std.mem.sort(usize, order[0..loads], phdrs, struct {
        fn lessThan(ctx: []ElfN.Phdr, a: usize, b: usize) bool {
            return ctx[a].offset < ctx[b].offset;
        }
    }.lessThan);
    if (loads == 0 or phdrs[order[0]].offset != 0) {
        // The headers are not loaded.
        const end = @max(@sizeOf(ElfN.Ehdr), @as(u64, ehdr.phoff) + phdrs.len * @sizeOf(ElfN.Phdr));
        if (loads != 0 and end > phdrs[order[0]].offset) return error.InvalidFile;
        try out.appendSlice(gpa, try slice(file, 0, end));
    } else if (ehdr.phoff >= phdrs[order[0]].filesz) return error.InvalidFile;
    const tracked: ?u64 = if (options.tracked) |t| t.* else null;
    const old_phdrs = try gpa.dupe(ElfN.Phdr, phdrs);
    defer gpa.free(old_phdrs);
    const is_loaded = try gpa.alloc(bool, count);
    defer gpa.free(is_loaded);
    @memset(is_loaded, false);
    for (order[0..loads]) |i| {
        const old = &old_phdrs[i];
        const alignment: u64 = @max(old.@"align", 1);
        var offset: u64 = out.items.len;
        offset = offset - offset % alignment + old.offset % alignment;
        if (offset < out.items.len) offset += alignment;
        try pad(gpa, &out, offset);
        try out.appendSlice(gpa, try slice(file, old.offset, old.filesz));
        phdrs[i].offset = @intCast(offset);
        if (tracked) |t| if (t >= old.offset and t - old.offset < old.filesz) {
            options.tracked.?.* = t - old.offset + offset;
        };
        for (old_shdrs, shdrs[0..count], is_loaded) |*old_shdr, *shdr, *loaded| {
            if (!old_shdr.flags.shf.ALLOC or old_shdr.type == .NULL) continue;
            if (old_shdr.addr < old.vaddr or old_shdr.addr - old.vaddr > old.memsz) continue;
            if (old_shdr.offset < old.offset) continue;
            shdr.offset = @intCast(old_shdr.offset - old.offset + offset);
            loaded.* = true;
        }
        for (old_phdrs, phdrs) |*old_ph, *ph| {
            if (old_ph.type == .LOAD or old_ph.type == .NULL or old_ph.memsz == 0 or old_ph.offset < old.offset) continue;
            if (old_ph.vaddr < old.vaddr or old_ph.vaddr - old.vaddr >= old.memsz) continue;
            ph.offset = @intCast(old_ph.offset - old.offset + offset);
        }
    }

    // The others.
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    const old_names = try slice(file, old_shdrs[names_index].offset, old_shdrs[names_index].size);
    try names.appendSlice(gpa, old_names);
    if (names.items.len == 0 or names.items[names.items.len - 1] != 0) try names.append(gpa, 0);
    for (options.extra, shdrs[count..]) |*extra, *shdr| {
        shdr.* = .{
            .name = @intCast(names.items.len),
            .type = extra.header.type,
            .flags = .{ .shf = extra.header.flags.shf },
            .addr = 0,
            .offset = 0,
            .size = @intCast(extra.contents.len),
            .link = extra.header.link,
            .info = extra.header.info,
            .addralign = @intCast(extra.header.addralign),
            .entsize = @intCast(extra.header.entsize),
        };
        try names.appendSlice(gpa, extra.name);
        try names.append(gpa, 0);
    }
    for (old_shdrs, shdrs[0..count], is_loaded, 0..) |*old, *shdr, loaded, i| {
        if (loaded) continue;
        if (old.type == .NULL or old.type == .NOBITS or (loads != 0 and old.flags.shf.ALLOC)) {
            if (i != 0) shdr.offset = @intCast(@min(old.offset, out.items.len));
            continue;
        }
        const contents = if (i == names_index) names.items else try slice(file, old.offset, old.size);
        const name = std.mem.sliceTo(try slice(names.items, old.name, names.items.len -| old.name), 0);
        const compressed: ?[]u8 = if (options.compress) |kind| compressed: {
            if (old.flags.shf.COMPRESSED or !std.mem.startsWith(u8, name, ".debug_")) break :compressed null;
            const bytes = finish.compress(gpa, io, contents, kind, old.addralign, is_64, endian) catch |err| switch (err) {
                error.WriteFailed => return error.OutOfMemory,
                else => |e| return e,
            };
            if (bytes.len + @alignOf(std.elf.Elf64.Chdr) <= contents.len) break :compressed bytes;
            gpa.free(bytes);
            break :compressed null;
        } else null;
        defer if (compressed) |bytes| gpa.free(bytes);
        if (compressed) |bytes| {
            shdr.size = @intCast(bytes.len);
            shdr.flags.shf.COMPRESSED = true;
            shdr.addralign = @alignOf(ElfN.Chdr);
        } else shdr.size = @intCast(contents.len);
        try pad(gpa, &out, std.mem.alignForward(u64, out.items.len, @max(shdr.addralign, 1)));
        shdr.offset = @intCast(out.items.len);
        try out.appendSlice(gpa, compressed orelse contents);
    }
    for (options.extra, shdrs[count..]) |*extra, *shdr| {
        try pad(gpa, &out, std.mem.alignForward(u64, out.items.len, @max(shdr.addralign, 1)));
        shdr.offset = @intCast(out.items.len);
        try out.appendSlice(gpa, extra.contents);
    }

    try pad(gpa, &out, std.mem.alignForward(u64, out.items.len, @alignOf(ElfN.Shdr)));
    ehdr.shoff = @intCast(out.items.len);
    if (shdrs.len >= std.elf.SHN_LORESERVE) {
        ehdr.shnum = 0;
        shdrs[0].size = @intCast(shdrs.len);
    } else ehdr.shnum = @intCast(shdrs.len);
    try out.ensureUnusedCapacity(gpa, shdrs.len * @sizeOf(ElfN.Shdr));
    for (shdrs) |shdr| store(ElfN.Shdr, out.addManyAsSliceAssumeCapacity(@sizeOf(ElfN.Shdr)), shdr, endian);
    store(ElfN.Ehdr, out.items[0..@sizeOf(ElfN.Ehdr)], ehdr, endian);
    for (phdrs, 0..) |ph, i| {
        const at: usize = @intCast(ehdr.phoff + i * @sizeOf(ElfN.Phdr));
        store(ElfN.Phdr, out.items[at..][0..@sizeOf(ElfN.Phdr)], ph, endian);
    }
    return out.toOwnedSlice(gpa);
}

fn pad(gpa: Allocator, out: *std.ArrayList(u8), offset: u64) Allocator.Error!void {
    const size = std.math.cast(usize, offset) orelse return error.OutOfMemory;
    try out.appendNTimes(gpa, 0, size - out.items.len);
}

fn slice(bytes: []const u8, offset: u64, size: u64) error{InvalidFile}![]const u8 {
    if (offset > bytes.len or size > bytes.len - offset) return error.InvalidFile;
    return bytes[@intCast(offset)..][0..@intCast(size)];
}

fn load(comptime T: type, bytes: []const u8, offset: u64, endian: std.lang.Endian) error{InvalidFile}!T {
    var r: std.Io.Reader = .fixed(try slice(bytes, offset, @sizeOf(T)));
    return r.takeStruct(T, endian) catch error.InvalidFile;
}

fn loadAll(
    comptime T: type,
    gpa: Allocator,
    bytes: []const u8,
    offset: u64,
    count: usize,
    endian: std.lang.Endian,
) (Allocator.Error || error{InvalidFile})![]T {
    _ = try slice(bytes, offset, @as(u64, count) * @sizeOf(T));
    const result = try gpa.alloc(T, count);
    errdefer gpa.free(result);
    for (result, 0..) |*item, i| item.* = try load(T, bytes, offset + i * @sizeOf(T), endian);
    return result;
}

fn store(comptime T: type, bytes: []u8, value: T, endian: std.lang.Endian) void {
    var w: std.Io.Writer = .fixed(bytes);
    w.writeStruct(value, endian) catch unreachable; // `bytes` has the size of `T`
}

test run {
    const gpa = std.testing.allocator;
    const ElfN = std.elf.Elf32;
    const names = "\x00.text\x00.debug_info\x00.names\x00";
    const debug: [5000]u8 = @splat(7);
    var file: [0x1100 + debug.len + names.len + 4 * @sizeOf(ElfN.Shdr)]u8 = @splat(0);
    const zeroes: [@sizeOf(ElfN.Ehdr)]u8 = @splat(0);
    var ehdr = std.mem.bytesToValue(ElfN.Ehdr, &zeroes);
    ehdr.ident = .{ .class = .@"32", .data = .@"2MSB", .version = 1, .osabi = .NONE, .abiversion = 0 };
    ehdr.type = .EXEC;
    ehdr.phoff = @sizeOf(ElfN.Ehdr);
    ehdr.phnum = 1;
    ehdr.shoff = 0x1100 + debug.len + names.len;
    ehdr.shnum = 4;
    ehdr.shstrndx = 3;
    store(ElfN.Ehdr, file[0..@sizeOf(ElfN.Ehdr)], ehdr, .big);
    store(ElfN.Phdr, file[ehdr.phoff..][0..@sizeOf(ElfN.Phdr)], .{
        .type = .LOAD,
        .offset = 0,
        .vaddr = 0x10000,
        .paddr = 0x10000,
        .filesz = 0x100,
        .memsz = 0x100,
        .flags = .{ .R = true },
        .@"align" = 0x1000,
    }, .big);
    file[0xf0] = 0x55;
    @memcpy(file[0x1100..][0..debug.len], &debug);
    @memcpy(file[0x1100 + debug.len ..][0..names.len], names);
    var shdrs: [4]ElfN.Shdr = @splat(std.mem.zeroes(ElfN.Shdr));
    shdrs[1].name = 1;
    shdrs[1].type = .PROGBITS;
    shdrs[1].flags.shf.ALLOC = true;
    shdrs[1].addr = 0x100f0;
    shdrs[1].offset = 0xf0;
    shdrs[1].size = 0x10;
    shdrs[2].name = 7;
    shdrs[2].type = .PROGBITS;
    shdrs[2].offset = 0x1100;
    shdrs[2].size = debug.len;
    shdrs[3].name = 19;
    shdrs[3].type = .STRTAB;
    shdrs[3].offset = 0x1100 + debug.len;
    shdrs[3].size = names.len;
    for (shdrs, 0..) |shdr, i|
        store(ElfN.Shdr, file[ehdr.shoff + i * @sizeOf(ElfN.Shdr) ..][0..@sizeOf(ElfN.Shdr)], shdr, .big);

    const result = try run(gpa, std.testing.io, &file, .{
        .compress = .ZLIB,
        .extra = &.{.{
            .name = ".rela.text",
            .header = .{
                .name = 0,
                .type = .RELA,
                .flags = .{ .shf = .{} },
                .addr = 0,
                .offset = 0,
                .size = 0,
                .link = 0,
                .info = 1,
                .addralign = 4,
                .entsize = 12,
            },
            .contents = "abcdefghijkl",
        }},
    });
    defer gpa.free(result);
    try std.testing.expect(result.len < 1500);
    try std.testing.expectEqual(0x55, result[0xf0]);
    const new = try load(ElfN.Ehdr, result, 0, .big);
    try std.testing.expectEqual(5, new.shnum);
    const text = try load(ElfN.Shdr, result, new.shoff + @sizeOf(ElfN.Shdr), .big);
    try std.testing.expectEqual(0xf0, text.offset);
    const info = try load(ElfN.Shdr, result, new.shoff + 2 * @sizeOf(ElfN.Shdr), .big);
    try std.testing.expect(info.flags.shf.COMPRESSED);
    const relocs = try load(ElfN.Shdr, result, new.shoff + 4 * @sizeOf(ElfN.Shdr), .big);
    try std.testing.expectEqualStrings("abcdefghijkl", result[relocs.offset..][0..relocs.size]);
    const new_names = try load(ElfN.Shdr, result, new.shoff + 3 * @sizeOf(ElfN.Shdr), .big);
    try std.testing.expectEqualStrings(".rela.text", std.mem.sliceTo(result[new_names.offset + relocs.name ..], 0));
}

const std = @import("std");
const Allocator = std.mem.Allocator;
const finish = @import("../Elf/finish.sig");
