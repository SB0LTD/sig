//! The last steps of a link, after every section was written: `--emit-relocs`,
//! `--compress-debug-sections`, `--build-id` and `--print-map`.

pub fn run(elf_file: *Elf) !void {
    const opts = &elf_file.opts;
    try closeGaps(elf_file);
    const adds_relocs = opts.emit_relocs and !elf_file.base.isRelocatable();
    if (adds_relocs or opts.compress_debug_sections != .none) try rewriteNonAlloc(elf_file, adds_relocs);
}

/// Sections that grew were moved to the end of the file and left their old place behind. Moves
/// everything together again: whole segments, and the sections that are not loaded. Addresses stay.
fn closeGaps(elf_file: *Elf) !void {
    const comp = elf_file.base.comp;
    const gpa = comp.gpa;
    // The next update writes to where things are, and a script decides about the layout itself.
    if (comp.config.incremental or elf_file.base.isRelocatable() or elf_file.scriptSections() != null) return;

    const Piece = struct {
        offset: u64,
        size: u64,
        alignment: u64,
        what: union(enum) { segment: usize, section: usize },

        fn lessThan(_: void, lhs: @This(), rhs: @This()) bool {
            return lhs.offset < rhs.offset;
        }
    };
    const phdrs = elf_file.phdrs.items;
    const shdrs = elf_file.sections.items(.shdr);
    var pieces: std.ArrayList(Piece) = try .initCapacity(gpa, phdrs.len + shdrs.len);
    defer pieces.deinit(gpa);
    for (phdrs, 0..) |phdr, i| {
        if (phdr.type != .LOAD or phdr.filesz == 0) continue;
        pieces.appendAssumeCapacity(.{
            .offset = phdr.offset,
            .size = phdr.filesz,
            .alignment = @max(phdr.@"align", 1),
            .what = .{ .segment = i },
        });
    }
    const loaded_count = pieces.items.len;
    for (shdrs, 0..) |shdr, i| {
        if (shdr.type == .NULL or shdr.type == .NOBITS or shdr.size == 0) continue;
        const loaded = for (pieces.items[0..loaded_count]) |piece| {
            if (shdr.offset >= piece.offset and shdr.offset < piece.offset + piece.size) break true;
        } else false;
        if (!loaded) pieces.appendAssumeCapacity(.{
            .offset = shdr.offset,
            .size = shdr.size,
            .alignment = @max(shdr.addralign, 1),
            .what = .{ .section = i },
        });
    }
    mem.sort(Piece, pieces.items, {}, Piece.lessThan);

    // In the order of the file every piece moves down or stays, so nothing is overwritten before
    // it was read.
    var pos: u64 = if (elf_file.ptr_width == .p64) @sizeOf(elf.Elf64.Ehdr) else @sizeOf(elf.Elf32.Ehdr);
    for (pieces.items) |piece| {
        // The offset within a page is that of the address.
        const rest = piece.offset % piece.alignment;
        var new_offset = pos - pos % piece.alignment + rest;
        if (new_offset < pos) new_offset += piece.alignment;
        if (new_offset >= piece.offset) {
            pos = @max(pos, piece.offset + piece.size);
            continue;
        }
        try moveDown(elf_file, piece.offset, new_offset, piece.size);
        const delta = piece.offset - new_offset;
        switch (piece.what) {
            .section => |i| shdrs[i].offset = new_offset,
            .segment => |i| {
                for (shdrs) |*shdr| {
                    if (shdr.type == .NULL or shdr.type == .NOBITS or !shdr.flags.shf.ALLOC) continue;
                    if (shdr.addr >= phdrs[i].vaddr and shdr.addr - phdrs[i].vaddr < piece.size and
                        shdr.offset >= piece.offset) shdr.offset -= delta;
                }
                // What is in it, too: the thread-local data, for example.
                for (phdrs, 0..) |*phdr, k| {
                    if (k == i or phdr.type == .LOAD or phdr.memsz == 0 or phdr.offset < piece.offset) continue;
                    if (phdr.vaddr >= phdrs[i].vaddr and phdr.vaddr - phdrs[i].vaddr < piece.size) phdr.offset -= delta;
                }
                phdrs[i].offset = new_offset;
            },
        }
        pos = new_offset + piece.size;
    }

    // Empty sections behind the end of their segment.
    for (shdrs) |*shdr| shdr.offset = @min(shdr.offset, pos);
    pos = mem.alignForward(u64, pos, 8);
    elf_file.shdr_table_offset = pos;
    pos += shdrs.len * @as(u64, if (elf_file.ptr_width == .p64) @sizeOf(elf.Elf64.Shdr) else @sizeOf(elf.Elf32.Shdr));
    try elf_file.setLength(pos);
    try elf_file.writePhdrTable();
    try elf_file.writeShdrTable();
}

/// Bytes that `--build-id` puts into its note.
pub fn buildIdSize(build_id: std.sig.BuildId) usize {
    return switch (build_id) {
        .none => 0,
        .fast => 8,
        .uuid, .md5 => 16,
        .sha1 => 20,
        .hexstring => |hs| hs.toSlice().len,
    };
}

/// What the Sig code of this program promises in `.note.gnu.property`: what all of its files have.
pub fn promisesOfSigCode(comp: *const Compilation) u32 {
    const zcu = comp.zcu.?;
    var all: u32 = std.math.maxInt(u32);
    for (zcu.alive_files.keys()) |index| {
        const file = zcu.fileByIndex(index);
        // These have no code, and their modules no options.
        if (file.is_builtin) continue;
        all &= if (file.mod) |mod| mod.branches().property() else 0;
    }
    return if (all == std.math.maxInt(u32)) 0 else all;
}

pub const build_id_header_size = @sizeOf(elf.Elf64.Nhdr) + 4;

/// Hashes the finished file and stores the result in `.note.gnu.build-id`. While the file is hashed
/// the note holds zeroes, so the same input always gives the same ID.
pub fn writeBuildId(elf_file: *Elf) !void {
    const shndx = elf_file.section_indexes.build_id orelse return;
    try writeBuildIdAt(&elf_file.base, elf_file.sections.items(.shdr)[shndx].offset);
}

/// `offset`: the place of the note in the file.
pub fn writeBuildIdAt(base: *link.File, offset: u64) !void {
    const comp = base.comp;
    const file = base.file.?;
    const build_id = base.build_id;
    const id_size = buildIdSize(build_id);

    var note: [build_id_header_size + 32]u8 = @splat(0);
    var writer: std.Io.Writer = .fixed(&note);
    writer.writeStruct(@as(elf.Elf64.Nhdr, .{
        .namesz = 4,
        .descsz = @intCast(id_size),
        .type = elf.NT_GNU_BUILD_ID,
    }), comp.getTarget().cpu.arch.endian()) catch unreachable;
    writer.writeAll("GNU\x00") catch unreachable;
    const id = note[build_id_header_size..][0..id_size];
    try file.writePositionalAll(comp.io, note[0 .. build_id_header_size + id_size], offset);

    switch (build_id) {
        .none => unreachable,
        .hexstring => |hs| @memcpy(id, hs.toSlice()),
        .uuid => {
            comp.io.random(id);
            // Version 4, variant 1.
            id[6] = (id[6] & 0x0f) | 0x40;
            id[8] = (id[8] & 0x3f) | 0x80;
        },
        .fast => {
            var hasher: std.hash.XxHash3 = .init(0);
            try hashFile(base, &hasher);
            mem.writeInt(u64, id[0..8], hasher.final(), .little);
        },
        .md5 => {
            var hasher: std.crypto.hash.Md5 = .init(.{});
            try hashFile(base, &hasher);
            hasher.final(id[0..16]);
        },
        .sha1 => {
            var hasher: std.crypto.hash.Sha1 = .init(.{});
            try hashFile(base, &hasher);
            hasher.final(id[0..20]);
        },
    }
    try file.writePositionalAll(comp.io, id, offset + build_id_header_size);
}

fn hashFile(base: *link.File, hasher: anytype) !void {
    const comp = base.comp;
    const gpa = comp.gpa;
    const buffer = try gpa.alloc(u8, 1024 * 1024);
    defer gpa.free(buffer);
    var offset: u64 = 0;
    while (true) {
        const amt = base.file.?.readPositionalAll(comp.io, buffer, offset) catch |err|
            return comp.link_diags.fail("failed to read the output file: {t}", .{err});
        hasher.update(buffer[0..amt]);
        if (amt < buffer.len) return;
        offset += amt;
    }
}

/// Lays out the sections that are not loaded again. They come after the loaded ones, so they can
/// move without changing any address.
fn rewriteNonAlloc(elf_file: *Elf, adds_relocs: bool) !void {
    const comp = elf_file.base.comp;
    const gpa = comp.gpa;
    const is_64 = elf_file.ptr_width == .p64;
    const old_count = elf_file.sections.len;

    if (adds_relocs) try addRelaSections(elf_file);

    var loaded_end: u64 = 0;
    for (elf_file.phdrs.items) |phdr| {
        if (phdr.type == .LOAD) loaded_end = @max(loaded_end, phdr.offset + phdr.filesz);
    }
    for (elf_file.sections.items(.shdr)) |shdr| {
        if (shdr.flags.shf.ALLOC and shdr.type != .NOBITS) loaded_end = @max(loaded_end, shdr.offset + shdr.size);
    }

    // Sections in the order of the file. Every one moves down or stays where it is, so nothing is
    // overwritten before it was read. `.shstrtab` can have grown and goes to the end.
    var order: std.ArrayList(u32) = try .initCapacity(gpa, old_count);
    defer order.deinit(gpa);
    const shdrs = elf_file.sections.items(.shdr);
    for (shdrs[0..old_count], 0..) |shdr, i| {
        if (shdr.type == .NULL or shdr.type == .NOBITS or shdr.flags.shf.ALLOC) continue;
        if (elf_file.section_indexes.shstrtab == @as(u32, @intCast(i))) continue;
        if (shdr.size == 0) continue;
        order.appendAssumeCapacity(@intCast(i));
    }
    mem.sort(u32, order.items, @as([]const elf.Elf64.Shdr, shdrs), struct {
        fn lessThan(ctx: []const elf.Elf64.Shdr, lhs: u32, rhs: u32) bool {
            return ctx[lhs].offset < ctx[rhs].offset;
        }
    }.lessThan);

    var pos = loaded_end;
    for (order.items) |shndx| {
        const shdr = &shdrs[shndx];
        const in_gap = shdr.offset < loaded_end;
        const compressed: ?[]u8 = try compressSection(elf_file, shdr.*);
        defer if (compressed) |bytes| gpa.free(bytes);
        const old_offset = shdr.offset;
        const old_size = shdr.size;
        if (compressed) |bytes| {
            shdr.size = bytes.len;
            shdr.flags.shf.COMPRESSED = true;
            shdr.addralign = if (is_64) @alignOf(elf.Elf64.Chdr) else @alignOf(elf.Elf32.Chdr);
        }
        // Compressed contents have a larger alignment, but `compressSection` leaves room for that.
        shdr.offset = mem.alignForward(u64, if (in_gap) old_offset else pos, @max(shdr.addralign, 1));
        if (!in_gap) pos = shdr.offset + shdr.size;
        if (compressed) |bytes| {
            try elf_file.pwriteAll(bytes, shdr.offset);
        } else if (shdr.offset != old_offset) {
            try moveDown(elf_file, old_offset, shdr.offset, old_size);
        }
    }

    if (elf_file.section_indexes.shstrtab) |shndx| {
        shdrs[shndx].offset = pos;
        shdrs[shndx].size = elf_file.shstrtab.items.len;
        try elf_file.pwriteAll(elf_file.shstrtab.items, pos);
        pos += elf_file.shstrtab.items.len;
    }

    for (shdrs[old_count..]) |*shdr| {
        pos = mem.alignForward(u64, pos, shdr.addralign);
        shdr.offset = pos;
        const relocs = try collectRelocs(elf_file, shdr.info);
        defer gpa.free(relocs);
        assert(relocs.len * class32.size(elf.Elf64.Rela, !is_64) == shdr.size);
        var buffer: std.Io.Writer.Allocating = try .initCapacity(gpa, @intCast(shdr.size));
        defer buffer.deinit();
        try class32.writeRelocs(&buffer.writer, relocs, !is_64, false);
        try elf_file.pwriteAll(buffer.written(), pos);
        pos += shdr.size;
    }

    pos = mem.alignForward(u64, pos, 8);
    elf_file.shdr_table_offset = pos;
    const shdr_size: u64 = if (is_64) @sizeOf(elf.Elf64.Shdr) else @sizeOf(elf.Elf32.Shdr);
    pos += shdrs.len * shdr_size;
    try elf_file.setLength(pos);
    try elf_file.writeShdrTable();
}

fn moveDown(elf_file: *Elf, old_offset: u64, new_offset: u64, size: u64) !void {
    assert(new_offset < old_offset);
    const comp = elf_file.base.comp;
    const gpa = comp.gpa;
    const buffer = try gpa.alloc(u8, @intCast(@min(size, 1024 * 1024)));
    defer gpa.free(buffer);
    var done: u64 = 0;
    while (done < size) {
        const chunk = buffer[0..@intCast(@min(size - done, buffer.len))];
        try readAll(elf_file, chunk, old_offset + done);
        try elf_file.pwriteAll(chunk, new_offset + done);
        done += chunk.len;
    }
}

pub fn readAll(elf_file: *Elf, buffer: []u8, offset: u64) error{AlreadyReported}!void {
    const comp = elf_file.base.comp;
    const amt = elf_file.base.file.?.readPositionalAll(comp.io, buffer, offset) catch |err|
        return comp.link_diags.fail("failed to read the output file: {t}", .{err});
    if (amt != buffer.len) return comp.link_diags.fail("the output file is shorter than expected", .{});
}

/// Returns null if the section stays as it is.
fn compressSection(elf_file: *Elf, shdr: elf.Elf64.Shdr) !?[]u8 {
    if (elf_file.opts.compress_debug_sections == .none) return null;
    if (shdr.flags.shf.COMPRESSED) return null;
    if (!mem.startsWith(u8, elf_file.getShString(shdr.name), ".debug_")) return null;
    const gpa = elf_file.base.comp.gpa;

    const contents = try gpa.alloc(u8, try elf_file.cast(usize, shdr.size));
    defer gpa.free(contents);
    try readAll(elf_file, contents, shdr.offset);

    const endian = elf_file.getTarget().cpu.arch.endian();
    const comp = elf_file.base.comp;
    const bytes = compress(gpa, comp.io, contents, switch (elf_file.opts.compress_debug_sections) {
        .none => unreachable,
        .zlib => .ZLIB,
        .zstd => .ZSTD,
    }, shdr.addralign, elf_file.ptr_width == .p64, endian) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => |e| return e,
    };
    if (bytes.len + @alignOf(elf.Elf64.Chdr) > contents.len) {
        gpa.free(bytes);
        return null;
    }
    return bytes;
}

pub fn compress(
    gpa: Allocator,
    io: std.Io,
    contents: []const u8,
    kind: elf.COMPRESS,
    addralign: u64,
    is_64: bool,
    endian: std.lang.Endian,
) (std.Io.Writer.Error || Allocator.Error || std.Io.Cancelable)![]u8 {
    var aw: std.Io.Writer.Allocating = try .initCapacity(gpa, contents.len / 2 + 64);
    defer aw.deinit();
    if (is_64) {
        try aw.writer.writeStruct(@as(elf.Elf64.Chdr, .{
            .type = kind,
            .reserved = 0,
            .size = contents.len,
            .addralign = @max(addralign, 1),
        }), endian);
    } else {
        try aw.writer.writeStruct(@as(elf.Elf32.Chdr, .{
            .type = kind,
            .size = @intCast(contents.len),
            .addralign = @intCast(@max(addralign, 1)),
        }), endian);
    }
    if (kind == .ZSTD) {
        try compressZstd(gpa, io, &aw.writer, contents);
        return aw.toOwnedSlice();
    }
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    const compressor = try gpa.create(std.compress.flate.Compress);
    defer gpa.destroy(compressor);
    compressor.* = try .init(&aw.writer, window, .zlib, .fastest);
    try compressor.writer.writeAll(contents);
    try compressor.finish();
    return aw.toOwnedSlice();
}

const Zstd = std.compress.zstd.Compress;

/// Pieces of the contents become frames of their own, made at the same time.
fn compressZstd(gpa: Allocator, io: std.Io, w: *std.Io.Writer, contents: []const u8) !void {
    const Frame = struct {
        input: []const u8,
        output: std.Io.Writer.Allocating,
        failed: bool = false,

        fn run(frame: *@This(), allocator: Allocator) void {
            const compressor = allocator.create(Zstd) catch {
                frame.failed = true;
                return;
            };
            defer allocator.destroy(compressor);
            compressor.writeFrame(&frame.output.writer, frame.input) catch {
                frame.failed = true;
            };
        }
    };
    const frames = try gpa.alloc(Frame, @max(1, std.math.divCeil(usize, contents.len, Zstd.frame_len_max) catch unreachable));
    defer gpa.free(frames);
    for (frames, 0..) |*frame, i| {
        const start = i * Zstd.frame_len_max;
        frame.* = .{
            .input = contents[start..@min(start + Zstd.frame_len_max, contents.len)],
            .output = .init(gpa),
        };
    }
    defer for (frames) |*frame| frame.output.deinit();
    var group: std.Io.Group = .init;
    for (frames) |*frame| group.async(io, Frame.run, .{ frame, gpa });
    try group.await(io);
    for (frames) |*frame| {
        if (frame.failed) return error.OutOfMemory;
        try w.writeAll(frame.output.written());
    }
}

fn addRelaSections(elf_file: *Elf) !void {
    const gpa = elf_file.base.comp.gpa;
    const symtab_shndx = elf_file.section_indexes.symtab orelse return;
    // With explicit addends for every processor: the contents have the final values.
    const entsize = class32.size(elf.Elf64.Rela, elf_file.ptr_width == .p32);
    const count = elf_file.sections.len;
    for (0..count) |i| {
        const shndx: u32 = @intCast(i);
        const n = countRelocs(elf_file, shndx);
        if (n == 0) continue;
        const name = try gpa.printSentinel(".rela{s}", .{
            elf_file.getShString(elf_file.sections.items(.shdr)[shndx].name),
        }, 0);
        defer gpa.free(name);
        const index = try elf_file.addSection(.{
            .name = try elf_file.insertShString(name),
            .type = @intFromEnum(elf.SHT.RELA),
            .flags = @as(u64, @as(elf.Word, @bitCast(elf.SHF{ .INFO_LINK = true }))),
            .link = symtab_shndx,
            .info = shndx,
            .addralign = elf_file.ptrWidthBytes(),
            .entsize = entsize,
        });
        elf_file.sections.items(.shdr)[index].size = n * entsize;
    }
}

fn countRelocs(elf_file: *Elf, shndx: u32) usize {
    if (elf_file.section_indexes.eh_frame == shndx) return eh_frame.calcEhFrameRelocs(elf_file);
    if (elf_file.sections.items(.shdr)[shndx].type == .NOBITS) return 0;
    var count: usize = 0;
    for (elf_file.sections.items(.atom_list_2)[shndx].atoms.keys()) |ref| {
        count += elf_file.atom(ref).?.relocs(elf_file).len;
    }
    if (elf_file.zigObjectPtr()) |zo| for (zo.atoms_indexes.items) |atom_index| {
        const atom = zo.atom(atom_index) orelse continue;
        if (atom.alive and atom.output_section_index == shndx) count += atom.relocs(elf_file).len;
    };
    return count;
}

/// Relocations of the output section `shndx`, sorted by address. The caller frees them.
fn collectRelocs(elf_file: *Elf, shndx: u32) ![]elf.Elf64.Rela {
    const gpa = elf_file.base.comp.gpa;
    var relocs: std.ArrayList(elf.Elf64.Rela) = try .initCapacity(gpa, countRelocs(elf_file, shndx));
    defer relocs.deinit(gpa);

    if (elf_file.section_indexes.eh_frame == shndx) {
        if (elf_file.zigObjectPtr()) |zo| if (zo.eh_frame_index) |sym_index| {
            const atom = zo.atom(zo.symbol(sym_index).ref.index).?;
            if (atom.alive) for (atom.relocs(elf_file)) |rel| {
                const target = zo.resolveSymbol(rel.info.sym, elf_file);
                relocs.appendAssumeCapacity(outputReloc(elf_file, atom.address(elf_file), 0, target, rel));
            };
        };
        for (elf_file.objects.items) |index| {
            const object = elf_file.file(index).?.object;
            for (object.cies.items) |cie| {
                if (!cie.alive) continue;
                for (cie.relocs(elf_file)) |rel| {
                    const target = object.resolveSymbol(rel.info.sym, elf_file);
                    relocs.appendAssumeCapacity(outputReloc(elf_file, @intCast(cie.address(elf_file)), cie.offset, target, rel));
                }
            }
            for (object.fdes.items) |fde| {
                if (!fde.alive) continue;
                for (fde.relocs(object)) |rel| {
                    const target = object.resolveSymbol(rel.info.sym, elf_file);
                    relocs.appendAssumeCapacity(outputReloc(elf_file, @intCast(fde.address(elf_file)), fde.offset, target, rel));
                }
            }
        }
    } else {
        for (elf_file.sections.items(.atom_list_2)[shndx].atoms.keys()) |ref| {
            appendAtomRelocs(elf_file, elf_file.atom(ref).?, &relocs);
        }
        if (elf_file.zigObjectPtr()) |zo| for (zo.atoms_indexes.items) |atom_index| {
            const atom = zo.atom(atom_index) orelse continue;
            if (atom.alive and atom.output_section_index == shndx) appendAtomRelocs(elf_file, atom, &relocs);
        };
    }

    mem.sort(elf.Elf64.Rela, relocs.items, {}, struct {
        fn lessThan(_: void, lhs: elf.Elf64.Rela, rhs: elf.Elf64.Rela) bool {
            return lhs.offset < rhs.offset;
        }
    }.lessThan);
    return relocs.toOwnedSlice(gpa);
}

fn appendAtomRelocs(elf_file: *Elf, atom: *const Atom, relocs: *std.ArrayList(elf.Elf64.Rela)) void {
    const file = atom.file(elf_file).?;
    for (atom.relocs(elf_file)) |rel| {
        const target = file.resolveSymbol(rel.info.sym, elf_file);
        relocs.appendAssumeCapacity(outputReloc(elf_file, atom.address(elf_file), 0, target, rel));
    }
}

/// In a linked file the offsets are addresses. References to sections stay relative to the section
/// that the symbol table has a symbol for.
fn outputReloc(elf_file: *Elf, base: i64, input_offset: u64, target: Elf.Ref, rel: elf.Elf64.Rela) elf.Elf64.Rela {
    var result = rel;
    result.offset = @intCast(base + @as(i64, @intCast(rel.offset - input_offset)));
    result.info.sym = 0;
    const sym = elf_file.symbol(target) orelse return result;
    if (sym.type(elf_file) == .SECTION) {
        // Null if the section was dropped, for example debug info of an unused function.
        const shndx = sym.outputShndx(elf_file) orelse return result;
        result.addend += sym.address(.{}, elf_file) - @as(i64, @intCast(elf_file.sections.items(.shdr)[shndx].addr));
        result.info.sym = @intCast(shndx);
    } else {
        result.info.sym = @intCast(sym.outputSymtabIndex(elf_file) orelse 0);
    }
    return result;
}

/// `--print-map`: addresses, sizes and alignments of sections, of the input sections in them and of
/// their symbols.
pub fn printMap(elf_file: *Elf) !void {
    const comp = elf_file.base.comp;
    const gpa = comp.gpa;

    // Symbols by the input section that has them.
    var symbols: std.array_hash_map.Auto(Elf.Ref, std.ArrayList(Elf.Ref)) = .empty;
    defer {
        for (symbols.values()) |*list| list.deinit(gpa);
        symbols.deinit(gpa);
    }
    for (elf_file.objects.items) |file_index| {
        const object = elf_file.file(file_index).?.object;
        for (object.symbols.items, 0..) |sym, i| {
            const atom = sym.atom(elf_file) orelse continue;
            if (!atom.alive or sym.file_index != file_index) continue;
            switch (sym.type(elf_file)) {
                .SECTION, .FILE => continue,
                else => {},
            }
            const gop = try symbols.getOrPut(gpa, atom.ref());
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(gpa, .{ .index = @intCast(i), .file = file_index });
        }
    }

    var buffer: [4096]u8 = undefined;
    var file_writer = std.Io.File.stdout().writer(comp.io, &buffer);
    writeMap(elf_file, &file_writer.interface, &symbols) catch
        return comp.link_diags.fail("--print-map: cannot write to the standard output", .{});
}

fn writeMap(
    elf_file: *Elf,
    w: *std.Io.Writer,
    symbols: *const std.array_hash_map.Auto(Elf.Ref, std.ArrayList(Elf.Ref)),
) std.Io.Writer.Error!void {
    try w.writeAll("             VMA     Size Align Out     In      Symbol\n");
    const slice = elf_file.sections.slice();
    for (slice.items(.shdr), slice.items(.atom_list_2), 0..) |shdr, list, i| {
        if (shdr.type == .NULL) continue;
        try mapLine(w, shdr.addr, shdr.size, shdr.addralign);
        try w.print("{s}\n", .{elf_file.getShString(shdr.name)});
        for (list.atoms.keys()) |ref| {
            const atom = elf_file.atom(ref).?;
            try mapLine(w, @intCast(atom.address(elf_file)), atom.size, atom.alignment.toByteUnits() orelse 1);
            try w.print("        {f}:({s})\n", .{ atom.file(elf_file).?.fmtPath(), atom.name(elf_file) });
            const refs = symbols.get(ref) orelse continue;
            for (refs.items) |sym_ref| {
                const sym = elf_file.symbol(sym_ref).?;
                try mapLine(w, @intCast(sym.address(.{ .plt = false }, elf_file)), sym.elfSym(elf_file).size, 1);
                try w.print("                {s}\n", .{sym.name(elf_file)});
            }
        }
        if (elf_file.zigObjectPtr()) |zo| for (zo.atoms_indexes.items) |atom_index| {
            const atom = zo.atom(atom_index) orelse continue;
            if (!atom.alive or atom.output_section_index != i) continue;
            try mapLine(w, @intCast(atom.address(elf_file)), atom.size, atom.alignment.toByteUnits() orelse 1);
            try w.print("                {s}\n", .{atom.name(elf_file)});
        };
    }
    try w.flush();
}

fn mapLine(w: *std.Io.Writer, address: u64, size: u64, alignment: u64) std.Io.Writer.Error!void {
    try w.print("{x:>16} {x:>8} {d:>5} ", .{ address, size, alignment });
}

test buildIdSize {
    try std.testing.expectEqual(@as(usize, 0), buildIdSize(.none));
    try std.testing.expectEqual(@as(usize, 20), buildIdSize(.sha1));
    try std.testing.expectEqual(@as(usize, 3), buildIdSize(.initHexString("abc")));
}

test compress {
    const gpa = std.testing.allocator;
    const contents: [3_000_000]u8 = @splat('x');
    for ([_]elf.COMPRESS{ .ZLIB, .ZSTD }) |kind| {
        const bytes = try compress(gpa, std.testing.io, &contents, kind, 1, true, .little);
        defer gpa.free(bytes);
        try std.testing.expect(bytes.len < 20_000);
        try std.testing.expectEqual(@as(u32, @backingInt(kind)), mem.readInt(u32, bytes[0..4], .little));
        try std.testing.expectEqual(@as(u64, contents.len), mem.readInt(u64, bytes[8..16], .little));

        var reader: std.Io.Reader = .fixed(bytes[@sizeOf(elf.Elf64.Chdr)..]);
        var result: std.Io.Writer.Allocating = .init(gpa);
        defer result.deinit();
        switch (kind) {
            .ZLIB => {
                var window: [std.compress.flate.max_window_len]u8 = undefined;
                var decompress: std.compress.flate.Decompress = .init(&reader, .zlib, &window);
                _ = try decompress.reader.streamRemaining(&result.writer);
            },
            .ZSTD => {
                var decompress: std.compress.zstd.Decompress = .init(&reader, &.{}, .{});
                _ = try decompress.reader.streamRemaining(&result.writer);
            },
            else => unreachable,
        }
        try std.testing.expectEqualSlices(u8, &contents, result.written());
    }
}

const std = @import("std");
const assert = std.safety.assert;
const elf = std.elf;
const mem = std.mem;
const Allocator = mem.Allocator;

const Atom = @import("Atom.sig");
const class32 = @import("class32.sig");
const Compilation = @import("../../Compilation.sig");
const Elf = @import("../Elf.sig");
const link = @import("../../link.sig");
const eh_frame = @import("eh_frame.sig");
