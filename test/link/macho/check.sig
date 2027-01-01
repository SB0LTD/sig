//! Reads Mach-O files back and verifies what dyld, the kernel and the debugger expect of them, so
//! that mistakes of the linker show without a Mac:
//!   sig run test/link/macho/check.sig -- FILE...
//! Takes programs, dynamic libraries, bundles, debug symbol files, object files and archives.
//! Prints every rule that is broken and ends with an error then.

const std = @import("std");
const macho = std.macho;
const mem = std.mem;
const Allocator = mem.Allocator;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) {
        std.debug.print("usage: check FILE...\n", .{});
        std.process.exit(2);
    }
    var failures: usize = 0;
    for (args[1..]) |path| {
        const bytes = std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .unlimited) catch |err| {
            std.debug.print("{s}: {t}\n", .{ path, err });
            failures += 1;
            continue;
        };
        const count = try checkFile(arena, path, bytes);
        if (count == 0) std.debug.print("{s}: ok\n", .{path});
        failures += count;
    }
    if (failures != 0) {
        std.debug.print("{d} rules broken\n", .{failures});
        std.process.exit(1);
    }
}

/// Returns how many rules are broken.
pub fn checkFile(arena: Allocator, name: []const u8, bytes: []const u8) !usize {
    if (mem.startsWith(u8, bytes, macho.ARMAG)) return checkArchive(arena, name, bytes);
    var c: Checker = .{ .arena = arena, .name = name, .bytes = bytes };
    c.check() catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        // Already reported, and the rest makes no sense then.
        error.Broken => {},
    };
    return c.failures;
}

fn checkArchive(arena: Allocator, name: []const u8, bytes: []const u8) error{OutOfMemory}!usize {
    var failures: usize = 0;
    var pos: usize = macho.ARMAG.len;
    var members: usize = 0;
    while (pos < bytes.len) {
        pos = mem.alignForward(usize, pos, 2);
        if (pos + @sizeOf(macho.ar_hdr) > bytes.len) break;
        const hdr = @as(*align(1) const macho.ar_hdr, @ptrCast(bytes[pos..].ptr)).*;
        pos += @sizeOf(macho.ar_hdr);
        const size = std.fmt.parseInt(usize, mem.trimEnd(u8, &hdr.ar_size, " "), 10) catch {
            std.debug.print("{s}: a member has no size\n", .{name});
            return failures + 1;
        };
        if (pos + size > bytes.len) {
            std.debug.print("{s}: a member ends after the archive\n", .{name});
            return failures + 1;
        }
        const whole = bytes[pos..][0..size];
        pos += size;
        if (!mem.startsWith(u8, &hdr.ar_name, "#1/")) continue;
        const name_len = std.fmt.parseInt(usize, mem.trimEnd(u8, hdr.ar_name[3..], " "), 10) catch continue;
        if (name_len > whole.len) continue;
        const member_name = mem.sliceTo(whole[0..name_len], 0);
        if (mem.startsWith(u8, member_name, "__.SYMDEF")) continue;
        members += 1;
        failures += try checkFile(arena, try arena.print("{s}({s})", .{ name, member_name }), whole[name_len..]);
    }
    if (members == 0) {
        std.debug.print("{s}: no objects in the archive\n", .{name});
        failures += 1;
    }
    return failures;
}

const Checker = struct {
    arena: Allocator,
    name: []const u8,
    bytes: []const u8,
    failures: usize = 0,

    header: macho.mach_header_64 = .{},
    page_size: u64 = 0,
    /// Of both processors: Rosetta runs programs for x86-64, whose pages are smaller, on pages of 16 KiB.
    segment_alignment: u64 = 0x4000,
    segments: std.ArrayList(macho.segment_command_64) = .empty,
    sections: std.ArrayList(macho.section_64) = .empty,
    /// For every section, the index of its segment.
    section_segments: std.ArrayList(u32) = .empty,
    dylib_count: u32 = 0,
    links_libsystem: bool = false,
    symtab: ?macho.symtab_command = null,
    dysymtab: ?macho.dysymtab_command = null,
    dyld_info: ?macho.dyld_info_command = null,
    chained_fixups: ?macho.linkedit_data_command = null,
    exports_trie: ?macho.linkedit_data_command = null,
    code_signature: ?macho.linkedit_data_command = null,
    entry: ?macho.entry_point_command = null,
    linkedit: std.ArrayList(Blob) = .empty,
    has_uuid: bool = false,
    has_id: bool = false,
    has_platform: bool = false,

    /// Addresses of the pointers that dyld changes.
    rebased: std.array_hash_map.Auto(u64, void) = .empty,
    bound: std.array_hash_map.Auto(u64, []const u8) = .empty,

    const Blob = struct { name: []const u8, off: u64, size: u64, alignment: u64 };
    const Error = error{ OutOfMemory, Broken };

    fn fail(c: *Checker, comptime fmt: []const u8, args: anytype) void {
        c.failures += 1;
        // One mistake can break a rule at every place.
        if (c.failures > 40) return;
        std.debug.print("{s}: " ++ fmt ++ "\n", .{c.name} ++ args);
    }

    fn broken(c: *Checker, comptime fmt: []const u8, args: anytype) error{Broken} {
        c.fail(fmt, args);
        return error.Broken;
    }

    fn read(c: *const Checker, comptime T: type, off: u64) ?T {
        if (off > c.bytes.len or c.bytes.len - off < @sizeOf(T)) return null;
        return @as(*align(1) const T, @ptrCast(c.bytes[@intCast(off)..].ptr)).*;
    }

    fn range(c: *const Checker, off: u64, size: u64) ?[]const u8 {
        if (off > c.bytes.len or c.bytes.len - off < size) return null;
        return c.bytes[@intCast(off)..][0..@intCast(size)];
    }

    fn check(c: *Checker) Error!void {
        c.header = c.read(macho.mach_header_64, 0) orelse return c.broken("shorter than a header", .{});
        if (c.header.magic != macho.MH_MAGIC_64) return c.broken("not a 64-bit Mach-O file: magic 0x{x}", .{c.header.magic});
        c.page_size = switch (c.header.cputype) {
            macho.CPU_TYPE_ARM64 => 0x4000,
            macho.CPU_TYPE_X86_64 => 0x1000,
            else => return c.broken("cpu type 0x{x}", .{c.header.cputype}),
        };
        try c.readLoadCommands();
        switch (c.header.filetype) {
            macho.MH_OBJECT => try c.checkObject(),
            macho.MH_EXECUTE, macho.MH_DYLIB, macho.MH_BUNDLE => try c.checkImage(),
            macho.MH_DSYM => {
                c.checkSegmentOrder();
                try c.checkSymtab();
                try c.checkDebugInfo();
            },
            else => |filetype| return c.broken("file type {d}", .{filetype}),
        }
    }

    fn readLoadCommands(c: *Checker) Error!void {
        const cmds = c.range(@sizeOf(macho.mach_header_64), c.header.sizeofcmds) orelse
            return c.broken("the load commands end after the file", .{});
        var it = macho.LoadCommandIterator.init(&c.header, cmds) catch
            return c.broken("invalid load commands", .{});
        while (it.next() catch return c.broken("a load command ends after the others", .{})) |lc| {
            if (lc.hdr.cmdsize % 8 != 0) c.fail("load command {t} has size {d}", .{ lc.hdr.cmd, lc.hdr.cmdsize });
            switch (lc.hdr.cmd) {
                .SEGMENT_64 => {
                    const seg = try c.command(lc, macho.segment_command_64);
                    if (seg.cmdsize != @sizeOf(macho.segment_command_64) + @as(u64, seg.nsects) * @sizeOf(macho.section_64))
                        return c.broken("segment {s} has size {d} with {d} sections", .{ seg.segName(), seg.cmdsize, seg.nsects });
                    const index: u32 = @intCast(c.segments.items.len);
                    try c.segments.append(c.arena, seg);
                    for (lc.getSections()) |sect| {
                        try c.sections.append(c.arena, sect);
                        try c.section_segments.append(c.arena, index);
                    }
                },
                .LOAD_DYLIB, .LOAD_WEAK_DYLIB, .REEXPORT_DYLIB, .LOAD_UPWARD_DYLIB, .LAZY_LOAD_DYLIB => {
                    _ = try c.command(lc, macho.dylib_command);
                    c.dylib_count += 1;
                    const path = lc.getDylibPathName();
                    if (path.len == 0) c.fail("a dynamic library without a name", .{});
                    if (mem.startsWith(u8, path, "/usr/lib/libSystem.")) c.links_libsystem = true;
                },
                .ID_DYLIB => {
                    _ = try c.command(lc, macho.dylib_command);
                    c.has_id = true;
                    if (lc.getDylibPathName().len == 0) c.fail("the library has an empty name", .{});
                },
                .SYMTAB => c.symtab = try c.command(lc, macho.symtab_command),
                .DYSYMTAB => c.dysymtab = try c.command(lc, macho.dysymtab_command),
                .DYLD_INFO, .DYLD_INFO_ONLY => c.dyld_info = try c.command(lc, macho.dyld_info_command),
                .DYLD_CHAINED_FIXUPS => {
                    c.chained_fixups = try c.command(lc, macho.linkedit_data_command);
                    try c.addBlob("chained fixups", lc, 8);
                },
                .DYLD_EXPORTS_TRIE => {
                    c.exports_trie = try c.command(lc, macho.linkedit_data_command);
                    try c.addBlob("exports trie", lc, 8);
                },
                .FUNCTION_STARTS => try c.addBlob("function starts", lc, 8),
                .DATA_IN_CODE => try c.addBlob("data in code", lc, 4),
                .CODE_SIGNATURE => {
                    c.code_signature = try c.command(lc, macho.linkedit_data_command);
                    try c.addBlob("code signature", lc, 16);
                },
                .MAIN => c.entry = try c.command(lc, macho.entry_point_command),
                .UUID => c.has_uuid = true,
                .BUILD_VERSION,
                .VERSION_MIN_MACOSX,
                .VERSION_MIN_IPHONEOS,
                .VERSION_MIN_TVOS,
                .VERSION_MIN_WATCHOS,
                => c.has_platform = true,
                else => {},
            }
        }
    }

    fn command(c: *Checker, lc: macho.LoadCommandIterator.LoadCommand, comptime T: type) Error!T {
        return lc.cast(T) orelse c.broken("load command {t} is too short", .{lc.hdr.cmd});
    }

    fn addBlob(c: *Checker, name: []const u8, lc: macho.LoadCommandIterator.LoadCommand, alignment: u64) Error!void {
        const cmd = try c.command(lc, macho.linkedit_data_command);
        try c.linkedit.append(c.arena, .{ .name = name, .off = cmd.dataoff, .size = cmd.datasize, .alignment = alignment });
    }

    fn checkImage(c: *Checker) Error!void {
        const is_exe = c.header.filetype == macho.MH_EXECUTE;
        if (!c.has_uuid) c.fail("no UUID", .{});
        if (!c.has_platform) c.fail("no platform and version", .{});
        if (!c.links_libsystem) c.fail("does not link libSystem, which dyld demands", .{});
        if (c.header.filetype == macho.MH_DYLIB and !c.has_id) c.fail("a library without LC_ID_DYLIB", .{});
        if (is_exe and c.header.flags & macho.MH_PIE == 0) c.fail("not position independent", .{});
        if (c.header.flags & macho.MH_DYLDLINK == 0) c.fail("not marked as input for dyld", .{});

        c.checkSegmentOrder();
        try c.checkSegments();
        c.checkSections();
        try c.checkLinkedit();
        try c.checkSymtab();
        try c.checkIndirectSymbols();

        if (is_exe) {
            const entry = c.entry orelse return c.broken("no LC_MAIN", .{});
            const text = c.findSegment("__TEXT") orelse return c.broken("no __TEXT", .{});
            const addr = text.vmaddr + entry.entryoff;
            const sect = c.sectionAt(addr);
            if (sect == null or !c.sections.items[sect.?].isCode()) {
                c.fail("the entry point 0x{x} is not in a section with code", .{addr});
            } else if (!c.segments.items[c.section_segments.items[sect.?]].initprot.EXEC) {
                c.fail("the entry point 0x{x} is not executable", .{addr});
            }
        }

        if (c.dyld_info) |info| {
            try c.checkRebases(info);
            try c.checkBinds(info.bind_off, info.bind_size, .normal);
            try c.checkBinds(info.weak_bind_off, info.weak_bind_size, .weak);
            try c.checkBinds(info.lazy_bind_off, info.lazy_bind_size, .lazy);
            try c.checkExports(info.export_off, info.export_size);
            if (c.chained_fixups != null) c.fail("both chained fixups and opcodes", .{});
        } else if (c.chained_fixups) |cmd| {
            try c.checkChains(cmd);
            if (c.exports_trie == null) c.fail("chained fixups without an exports trie", .{});
        } else {
            return c.broken("nothing tells dyld what to relocate", .{});
        }
        c.checkPointerSections();
        c.checkThreadLocals();
        if (c.exports_trie) |cmd| try c.checkExports(cmd.dataoff, cmd.datasize);
        try c.checkUnwindInfo();

        if (c.code_signature) |cmd| {
            try c.checkCodeSignature(cmd);
        } else if (c.header.cputype == macho.CPU_TYPE_ARM64) {
            c.fail("no code signature, which the kernel demands", .{});
        }
    }

    /// Newer versions of dyld refuse files whose segments are not in order.
    fn checkSegmentOrder(c: *Checker) void {
        var vm_end: u64 = 0;
        var file_end: u64 = 0;
        const is_image = c.header.filetype != macho.MH_DSYM;
        for (c.segments.items) |seg| {
            if (seg.vmaddr < vm_end) c.fail("segment {s} at 0x{x} overlaps or precedes the one before it, which ends at 0x{x}", .{
                seg.segName(), seg.vmaddr, vm_end,
            });
            vm_end = seg.vmaddr + seg.vmsize;
            if (seg.filesize == 0) continue;
            // The segments of the program have no contents in a debug symbol file.
            if (!is_image and c.range(seg.fileoff, seg.filesize) == null) continue;
            if (seg.fileoff < file_end) c.fail("segment {s} at offset 0x{x} overlaps or precedes the one before it, which ends at 0x{x}", .{
                seg.segName(), seg.fileoff, file_end,
            });
            file_end = seg.fileoff + seg.filesize;
        }
    }

    fn checkSegments(c: *Checker) Error!void {
        for (c.segments.items, 0..) |seg, i| {
            const name = seg.segName();
            if (seg.vmaddr % c.segment_alignment != 0) c.fail("segment {s} at 0x{x} is not at a page", .{ name, seg.vmaddr });
            if (seg.vmsize % c.segment_alignment != 0) c.fail("the size 0x{x} of segment {s} is not in pages", .{ seg.vmsize, name });
            if (seg.filesize != 0 and seg.fileoff % c.segment_alignment != 0) c.fail("segment {s} at offset 0x{x} is not at a page", .{ name, seg.fileoff });
            if (seg.filesize > seg.vmsize) c.fail("segment {s} has more contents than memory: 0x{x}, 0x{x}", .{ name, seg.filesize, seg.vmsize });
            if (c.range(seg.fileoff, seg.filesize) == null) return c.broken("segment {s} ends after the file", .{name});
            if (seg.initprot.WRITE and seg.initprot.EXEC) c.fail("segment {s} is writable and executable", .{name});
            if (mem.eql(u8, name, "__TEXT")) {
                if (seg.fileoff != 0) c.fail("__TEXT does not have the header", .{});
                if (seg.initprot.WRITE or !seg.initprot.EXEC or !seg.initprot.READ) c.fail("__TEXT is not readable and executable", .{});
                if (@sizeOf(macho.mach_header_64) + @as(u64, c.header.sizeofcmds) > seg.filesize)
                    c.fail("the load commands end after __TEXT", .{});
            }
            if (mem.eql(u8, name, "__PAGEZERO") and (i != 0 or seg.vmaddr != 0 or seg.filesize != 0))
                c.fail("invalid __PAGEZERO", .{});
            for (c.segments.items[0..i]) |other| {
                if (mem.eql(u8, name, other.segName())) c.fail("two segments {s}", .{name});
            }
        }
        const last = c.segments.last() orelse return c.broken("no segments", .{});
        if (!mem.eql(u8, last.segName(), "__LINKEDIT")) return c.broken("the last segment is {s} and not __LINKEDIT", .{last.segName()});
        if (c.findSegment("__TEXT") == null) return c.broken("no __TEXT", .{});
        if (last.fileoff + last.filesize != c.bytes.len)
            c.fail("the file has 0x{x} bytes and __LINKEDIT ends at 0x{x}", .{ c.bytes.len, last.fileoff + last.filesize });
    }

    fn checkSections(c: *Checker) void {
        var end: u64 = 0;
        var segment: ?u32 = null;
        var had_zerofill = false;
        const headers_end = @sizeOf(macho.mach_header_64) + @as(u64, c.header.sizeofcmds);
        for (c.sections.items, c.section_segments.items) |sect, seg_index| {
            const seg = c.segments.items[seg_index];
            const args = .{ sect.segName(), sect.sectName(), sect.addr };
            if (segment != seg_index) {
                segment = seg_index;
                end = seg.vmaddr;
                had_zerofill = false;
            }
            if (!mem.eql(u8, sect.segName(), seg.segName())) c.fail("section {s},{s} at 0x{x} is in another segment", args);
            if (sect.addr < end) c.fail("section {s},{s} at 0x{x} overlaps or precedes the one before it", args);
            if (sect.addr < seg.vmaddr or sect.addr + sect.size > seg.vmaddr + seg.vmsize)
                c.fail("section {s},{s} at 0x{x} is not within its segment", args);
            if (sect.@"align" > 15 or sect.addr % (@as(u64, 1) << @intCast(@min(sect.@"align", 63))) != 0)
                c.fail("section {s},{s} at 0x{x} is not aligned", args);
            end = sect.addr + sect.size;
            if (sect.size == 0) continue;
            if (sect.isZerofill()) {
                had_zerofill = true;
                // What the file has for this part of the page is what the program sees.
                const file_end = seg.vmaddr + seg.filesize;
                if (sect.addr < file_end) {
                    const len = @min(sect.size, file_end - sect.addr);
                    const contents = c.range(seg.fileoff + (sect.addr - seg.vmaddr), len) orelse continue;
                    if (!mem.allEqual(u8, contents, 0)) c.fail("zero-filled section {s},{s} at 0x{x} is not zero", args);
                }
                continue;
            }
            if (had_zerofill) c.fail("section {s},{s} at 0x{x} comes after a zero-filled one", args);
            if (sect.addr -% seg.vmaddr != sect.offset -% seg.fileoff)
                c.fail("the offset of section {s},{s} at 0x{x} does not match its address", args);
            if (sect.offset < headers_end) c.fail("section {s},{s} at 0x{x} overlaps the load commands", args);
            if (sect.offset + sect.size > seg.fileoff + seg.filesize) c.fail("section {s},{s} at 0x{x} has contents outside of the segment", args);
            if (sect.isCode() and !seg.initprot.EXEC) c.fail("section {s},{s} at 0x{x} has code and is not executable", args);
        }
    }

    fn checkLinkedit(c: *Checker) Error!void {
        const seg = c.segments.items[c.segments.items.len - 1];
        if (c.dyld_info) |info| {
            const names = [_][]const u8{ "rebase opcodes", "bind opcodes", "weak bind opcodes", "lazy bind opcodes", "exports trie" };
            const offs = [_]u32{ info.rebase_off, info.bind_off, info.weak_bind_off, info.lazy_bind_off, info.export_off };
            const sizes = [_]u32{ info.rebase_size, info.bind_size, info.weak_bind_size, info.lazy_bind_size, info.export_size };
            for (names, offs, sizes) |name, off, size|
                try c.linkedit.append(c.arena, .{ .name = name, .off = off, .size = size, .alignment = 8 });
        }
        if (c.symtab) |cmd| {
            try c.linkedit.append(c.arena, .{ .name = "symbols", .off = cmd.symoff, .size = @as(u64, cmd.nsyms) * @sizeOf(macho.nlist_64), .alignment = 8 });
            try c.linkedit.append(c.arena, .{ .name = "strings", .off = cmd.stroff, .size = cmd.strsize, .alignment = 1 });
        }
        if (c.dysymtab) |cmd|
            try c.linkedit.append(c.arena, .{ .name = "indirect symbols", .off = cmd.indirectsymoff, .size = @as(u64, cmd.nindirectsyms) * 4, .alignment = 4 });

        const lessThan = struct {
            fn lessThan(_: void, a: Blob, b: Blob) bool {
                return a.off < b.off;
            }
        }.lessThan;
        mem.sort(Blob, c.linkedit.items, {}, lessThan);
        var end = seg.fileoff;
        for (c.linkedit.items) |blob| {
            if (blob.size == 0) continue;
            if (blob.off < end) c.fail("{s} at offset 0x{x} overlap what comes before", .{ blob.name, blob.off });
            if (blob.off % blob.alignment != 0) c.fail("{s} at offset 0x{x} are not aligned", .{ blob.name, blob.off });
            end = blob.off + blob.size;
            if (end > seg.fileoff + seg.filesize) return c.broken("{s} end after __LINKEDIT", .{blob.name});
        }
    }

    fn checkSymtab(c: *Checker) Error!void {
        const cmd = c.symtab orelse return c.broken("no symbol table", .{});
        if (c.range(cmd.symoff, @as(u64, cmd.nsyms) * @sizeOf(macho.nlist_64)) == null) return c.broken("the symbols end after the file", .{});
        const strings = c.range(cmd.stroff, cmd.strsize) orelse return c.broken("the strings end after the file", .{});
        if (strings.len > 0 and strings[strings.len - 1] != 0) c.fail("the last string has no end", .{});

        const dy = c.dysymtab;
        if (dy) |d| {
            if (d.ilocalsym != 0 or d.iextdefsym != d.nlocalsym or d.iundefsym != d.iextdefsym + d.nextdefsym or
                d.iundefsym + d.nundefsym != cmd.nsyms)
            {
                return c.broken("the groups of symbols do not cover the {d} symbols", .{cmd.nsyms});
            }
        }
        for (0..cmd.nsyms) |i| {
            const sym = c.read(macho.nlist_64, cmd.symoff + i * @sizeOf(macho.nlist_64)).?;
            if (sym.n_strx >= strings.len and sym.n_strx != 0) {
                c.fail("symbol {d} has no name", .{i});
                continue;
            }
            const name = mem.sliceTo(strings[@min(sym.n_strx, strings.len)..], 0);
            const is_stab = sym.n_type.bits.is_stab != 0;
            if (dy) |d| {
                const is_undef = sym.n_type.bits.type == .undf;
                const group: enum { local, extdef, undef } = if (i < d.iextdefsym) .local else if (i < d.iundefsym) .extdef else .undef;
                const fits = switch (group) {
                    .local => is_stab or !sym.n_type.bits.ext or sym.n_type.bits.pext,
                    .extdef => !is_stab and sym.n_type.bits.ext and (!is_undef or sym.n_value != 0),
                    .undef => !is_stab and sym.n_type.bits.ext and is_undef,
                };
                if (!fits) c.fail("symbol {d} '{s}' is among the {t} ones", .{ i, name, group });
                if (group == .undef and c.header.flags & macho.MH_TWOLEVEL != 0 and c.header.filetype != macho.MH_OBJECT and c.header.filetype != macho.MH_DSYM) {
                    const ordinal = @as(u16, @bitCast(sym.n_desc)) >> 8;
                    // 0xfe: any library, 0xff: the program.
                    if (ordinal > c.dylib_count and ordinal < 0xfe) c.fail("symbol '{s}' is from library {d} of {d}", .{ name, ordinal, c.dylib_count });
                }
            }
            if (is_stab or sym.n_type.bits.type != .sect) continue;
            if (sym.n_sect == 0 or sym.n_sect > c.sections.items.len) {
                c.fail("symbol '{s}' is in section {d} of {d}", .{ name, sym.n_sect, c.sections.items.len });
                continue;
            }
            if (c.header.filetype == macho.MH_DSYM) continue;
            const sect = c.sections.items[sym.n_sect - 1];
            // The names of the image itself.
            if (mem.startsWith(u8, name, "__mh_") or mem.eql(u8, name, "___dso_handle")) {
                if (c.header.filetype == macho.MH_OBJECT) continue;
                // Only a program has this one; `std.c` has another in its place elsewhere.
                if (c.header.filetype != macho.MH_EXECUTE and mem.eql(u8, name, "__mh_execute_header")) continue;
                const text = c.findSegment("__TEXT") orelse continue;
                if (sym.n_value != text.vmaddr) c.fail("symbol '{s}' is 0x{x} and not the header, 0x{x}", .{ name, sym.n_value, text.vmaddr });
                const is_exported = sym.n_type.bits.ext and !sym.n_type.bits.pext;
                if (is_exported and !mem.eql(u8, name, "__mh_execute_header")) c.fail("symbol '{s}' is exported", .{name});
                continue;
            }
            // Other symbols of the linker mark places outside of sections.
            if (mem.find(u8, name, "$") != null) continue;
            if (sym.n_value < sect.addr or sym.n_value > sect.addr + sect.size)
                c.fail("symbol '{s}' at 0x{x} is not within its section {s},{s}", .{ name, sym.n_value, sect.segName(), sect.sectName() });
        }
    }

    fn checkIndirectSymbols(c: *Checker) Error!void {
        const dy = c.dysymtab orelse return;
        const nsyms = if (c.symtab) |cmd| cmd.nsyms else 0;
        for (0..dy.nindirectsyms) |i| {
            const index = c.read(u32, dy.indirectsymoff + i * 4) orelse return c.broken("the indirect symbols end after the file", .{});
            // INDIRECT_SYMBOL_LOCAL and INDIRECT_SYMBOL_ABS
            if (index & 0xc000_0000 != 0) continue;
            if (index >= nsyms) c.fail("indirect symbol {d} is symbol {d} of {d}", .{ i, index, nsyms });
        }
        for (c.sections.items) |sect| {
            const entry_size: u64 = switch (sect.type()) {
                macho.S_SYMBOL_STUBS => sect.reserved2,
                macho.S_NON_LAZY_SYMBOL_POINTERS, macho.S_LAZY_SYMBOL_POINTERS => 8,
                else => continue,
            };
            if (entry_size == 0) {
                c.fail("section {s} has no size of entries", .{sect.sectName()});
            } else if (sect.reserved1 + sect.size / entry_size > dy.nindirectsyms) {
                c.fail("section {s} has more entries than indirect symbols", .{sect.sectName()});
            }
        }
    }

    /// Where dyld is about to write a pointer.
    fn slot(c: *Checker, what: []const u8, seg_index: ?u4, off: u64) Error!u64 {
        const index = seg_index orelse return c.broken("{s}: no segment", .{what});
        if (index >= c.segments.items.len) return c.broken("{s}: segment {d} of {d}", .{ what, index, c.segments.items.len });
        const seg = c.segments.items[index];
        const addr = seg.vmaddr +% off;
        if (off > seg.vmsize or seg.vmsize - off < 8) return c.broken("{s}: offset 0x{x} is not within segment {s}", .{ what, off, seg.segName() });
        if (!seg.initprot.WRITE) c.fail("{s}: 0x{x} in segment {s} is not writable", .{ what, addr, seg.segName() });
        if (off + 8 > seg.filesize) c.fail("{s}: 0x{x} in segment {s} has no contents", .{ what, addr, seg.segName() });
        const sect = c.sectionAt(addr);
        if (sect == null or c.sections.items[sect.?].isZerofill()) c.fail("{s}: 0x{x} is not in a section with contents", .{ what, addr });
        return addr;
    }

    fn checkRebases(c: *Checker, info: macho.dyld_info_command) Error!void {
        const what = "rebase opcodes";
        var r: std.Io.Reader = .fixed(c.range(info.rebase_off, info.rebase_size) orelse return c.broken(what ++ " end after the file", .{}));
        var seg: ?u4 = null;
        var off: u64 = 0;
        while (r.takeByte() catch null) |byte| {
            const imm: u4 = @truncate(byte);
            switch (byte & macho.REBASE_OPCODE_MASK) {
                macho.REBASE_OPCODE_DONE => break,
                macho.REBASE_OPCODE_SET_TYPE_IMM => if (imm != macho.REBASE_TYPE_POINTER) c.fail(what ++ ": type {d}", .{imm}),
                macho.REBASE_OPCODE_SET_SEGMENT_AND_OFFSET_ULEB => {
                    seg = imm;
                    off = try c.uleb(&r, what);
                },
                macho.REBASE_OPCODE_ADD_ADDR_ULEB => off +%= try c.uleb(&r, what),
                macho.REBASE_OPCODE_ADD_ADDR_IMM_SCALED => off +%= @as(u64, imm) * 8,
                macho.REBASE_OPCODE_DO_REBASE_IMM_TIMES => for (0..imm) |_| {
                    try c.rebase(seg, off);
                    off +%= 8;
                },
                macho.REBASE_OPCODE_DO_REBASE_ULEB_TIMES => {
                    const count = try c.uleb(&r, what);
                    for (0..@intCast(count)) |_| {
                        try c.rebase(seg, off);
                        off +%= 8;
                    }
                },
                macho.REBASE_OPCODE_DO_REBASE_ADD_ADDR_ULEB => {
                    try c.rebase(seg, off);
                    off +%= (try c.uleb(&r, what)) +% 8;
                },
                macho.REBASE_OPCODE_DO_REBASE_ULEB_TIMES_SKIPPING_ULEB => {
                    const count = try c.uleb(&r, what);
                    const skip = try c.uleb(&r, what);
                    for (0..@intCast(count)) |_| {
                        try c.rebase(seg, off);
                        off +%= skip +% 8;
                    }
                },
                else => return c.broken(what ++ ": 0x{x}", .{byte}),
            }
        }
    }

    fn rebase(c: *Checker, seg_index: ?u4, off: u64) Error!void {
        const addr = try c.slot("rebase opcodes", seg_index, off);
        const gop = try c.rebased.getOrPut(c.arena, addr);
        if (gop.found_existing) c.fail("the pointer at 0x{x} is rebased twice", .{addr});
        const seg = c.segments.items[seg_index.?];
        const target = c.read(u64, seg.fileoff + off) orelse return;
        for (c.segments.items) |other| {
            if (other.vmaddr == 0 and other.filesize == 0) continue;
            if (target >= other.vmaddr and target <= other.vmaddr + other.vmsize) return;
        }
        c.fail("the pointer at 0x{x} is rebased and has the value 0x{x}, which is not within the program", .{ addr, target });
    }

    fn checkBinds(c: *Checker, start: u64, size: u64, kind: enum { normal, weak, lazy }) Error!void {
        const what = "bind opcodes";
        var r: std.Io.Reader = .fixed(c.range(start, size) orelse return c.broken(what ++ " end after the file", .{}));
        var seg: ?u4 = null;
        var off: u64 = 0;
        var ordinal: ?i64 = null;
        var symbol: ?[]const u8 = null;
        while (r.takeByte() catch null) |byte| {
            const imm: u4 = @truncate(byte);
            switch (byte & macho.BIND_OPCODE_MASK) {
                // Ends one symbol of the lazy ones, and all of the others.
                macho.BIND_OPCODE_DONE => if (kind != .lazy) break,
                macho.BIND_OPCODE_SET_DYLIB_ORDINAL_IMM => ordinal = imm,
                macho.BIND_OPCODE_SET_DYLIB_ORDINAL_ULEB => ordinal = @intCast(@min(try c.uleb(&r, what), std.math.maxInt(i32))),
                macho.BIND_OPCODE_SET_DYLIB_SPECIAL_IMM => ordinal = if (imm == 0) 0 else @as(i64, imm) - 16,
                macho.BIND_OPCODE_SET_SYMBOL_TRAILING_FLAGS_IMM => symbol = r.takeSentinel(0) catch
                    return c.broken(what ++ ": a name without an end", .{}),
                macho.BIND_OPCODE_SET_TYPE_IMM => if (imm != macho.BIND_TYPE_POINTER) c.fail(what ++ ": type {d}", .{imm}),
                macho.BIND_OPCODE_SET_ADDEND_SLEB => _ = r.takeLeb128(i64) catch
                    return c.broken(what ++ ": invalid number", .{}),
                macho.BIND_OPCODE_SET_SEGMENT_AND_OFFSET_ULEB => {
                    seg = imm;
                    off = try c.uleb(&r, what);
                },
                macho.BIND_OPCODE_ADD_ADDR_ULEB => off +%= try c.uleb(&r, what),
                macho.BIND_OPCODE_DO_BIND,
                macho.BIND_OPCODE_DO_BIND_ADD_ADDR_ULEB,
                macho.BIND_OPCODE_DO_BIND_ADD_ADDR_IMM_SCALED,
                macho.BIND_OPCODE_DO_BIND_ULEB_TIMES_SKIPPING_ULEB,
                => |opcode| {
                    const name = symbol orelse return c.broken(what ++ ": no symbol", .{});
                    if (kind != .weak) {
                        const from = ordinal orelse return c.broken(what ++ ": no library for '{s}'", .{name});
                        if (from > c.dylib_count or from < -3) c.fail("'{s}' is from library {d} of {d}", .{ name, from, c.dylib_count });
                    }
                    var count: u64 = 1;
                    var skip: u64 = 0;
                    switch (opcode) {
                        macho.BIND_OPCODE_DO_BIND => {},
                        macho.BIND_OPCODE_DO_BIND_ADD_ADDR_ULEB => skip = try c.uleb(&r, what),
                        macho.BIND_OPCODE_DO_BIND_ADD_ADDR_IMM_SCALED => skip = @as(u64, imm) * 8,
                        else => {
                            count = try c.uleb(&r, what);
                            skip = try c.uleb(&r, what);
                        },
                    }
                    for (0..@intCast(count)) |_| {
                        const addr = try c.slot(what, seg, off);
                        const gop = try c.bound.getOrPut(c.arena, addr);
                        // Weak ones are bound to a library first, and lazy ones rebased.
                        if (kind == .normal) {
                            if (gop.found_existing) c.fail("the pointer at 0x{x} is bound twice", .{addr});
                            if (c.rebased.contains(addr)) c.fail("the pointer at 0x{x} is rebased and bound to '{s}'", .{ addr, name });
                        }
                        if (kind == .lazy and !c.rebased.contains(addr)) c.fail("the lazy pointer at 0x{x} for '{s}' is not rebased", .{ addr, name });
                        if (!gop.found_existing) gop.value_ptr.* = name;
                        off +%= skip +% 8;
                    }
                },
                else => return c.broken(what ++ ": 0x{x}", .{byte}),
            }
        }
    }

    /// The pointers of every page are a list, whose start is in the load command.
    fn checkChains(c: *Checker, cmd: macho.linkedit_data_command) Error!void {
        const what = "chained fixups";
        const blob = c.range(cmd.dataoff, cmd.datasize) orelse return c.broken(what ++ " end after the file", .{});
        const Header = macho.dyld_chained_fixups_header;
        const header = readAt(Header, blob, 0) orelse return c.broken(what ++ " are too short", .{});
        if (header.fixups_version != 0) return c.broken(what ++ ": version {d}", .{header.fixups_version});
        if (header.symbols_format != .uncompressed) return c.broken(what ++ ": compressed names", .{});
        if (header.symbols_offset > blob.len) return c.broken(what ++ ": the names are at 0x{x} of 0x{x}", .{ header.symbols_offset, blob.len });
        const names = blob[header.symbols_offset..];

        const imports = try c.arena.alloc([]const u8, header.imports_count);
        for (imports, 0..) |*import, i| {
            var ordinal: i32 = undefined;
            var name_offset: u32 = undefined;
            switch (header.imports_format) {
                .no_addend => {
                    const bits = (readAt(macho.dyld_chained_import, blob, header.imports_offset + i * 4) orelse
                        return c.broken(what ++ ": import {d} ends after them", .{i})).bits;
                    ordinal = if (bits.lib_ordinal > 0xf0) @as(i8, @bitCast(bits.lib_ordinal)) else bits.lib_ordinal;
                    name_offset = bits.name_offset;
                },
                .addend_64 => {
                    const bits = (readAt(macho.dyld_chained_import_addend64, blob, header.imports_offset + i * 16) orelse
                        return c.broken(what ++ ": import {d} ends after them", .{i})).bits;
                    ordinal = if (bits.lib_ordinal > 0xfff0) @as(i16, @bitCast(bits.lib_ordinal)) else bits.lib_ordinal;
                    name_offset = bits.name_offset;
                },
                else => return c.broken(what ++ ": format {d} of imports", .{@backingInt(header.imports_format)}),
            }
            if (name_offset >= names.len) return c.broken(what ++ ": import {d} has its name at 0x{x} of 0x{x}", .{ i, name_offset, names.len });
            import.* = mem.sliceTo(names[name_offset..], 0);
            if (import.len == 0) c.fail(what ++ ": import {d} has no name", .{i});
            if (ordinal > c.dylib_count or ordinal < -3) c.fail("'{s}' is from library {d} of {d}", .{ import.*, ordinal, c.dylib_count });
        }

        const segment_count = readAt(u32, blob, header.starts_offset) orelse return c.broken(what ++ ": no starts", .{});
        if (segment_count != c.segments.items.len) return c.broken(what ++ ": {d} segments instead of {d}", .{ segment_count, c.segments.items.len });
        const base = c.findSegment("__TEXT").?.vmaddr;
        for (c.segments.items, 0..) |seg, i| {
            const starts_off = readAt(u32, blob, header.starts_offset + 4 + i * 4) orelse return c.broken(what ++ ": no starts", .{});
            if (starts_off == 0) continue;
            const at: u64 = @as(u64, header.starts_offset) + starts_off;
            const size = readAt(u32, blob, at);
            const page_size = readAt(u16, blob, at + 4);
            const format = readAt(u16, blob, at + 6);
            const segment_offset = readAt(u64, blob, at + 8);
            const page_count = readAt(u16, blob, at + 20) orelse return c.broken(what ++ ": the starts of {s} end after them", .{seg.segName()});
            if (at % 8 != 0) c.fail(what ++ ": the starts of {s} are not aligned", .{seg.segName()});
            if (size.? < 22 + 2 * @as(u32, page_count)) c.fail(what ++ ": the starts of {s} have size {d}", .{ seg.segName(), size.? });
            if (page_size.? != c.page_size) c.fail(what ++ ": pages of 0x{x}", .{page_size.?});
            if (format.? != 2) return c.broken(what ++ ": pointer format {d}", .{format.?});
            if (segment_offset.? != seg.vmaddr - base) c.fail(what ++ ": segment {s} at 0x{x}", .{ seg.segName(), segment_offset.? });
            if (@as(u64, page_count) * c.page_size > seg.vmsize) c.fail(what ++ ": {d} pages of {s}", .{ page_count, seg.segName() });
            for (0..page_count) |page| {
                const page_start = readAt(u16, blob, at + 22 + page * 2) orelse return c.broken(what ++ ": the starts of {s} end after them", .{seg.segName()});
                if (page_start == 0xffff) continue;
                var off: u64 = page_start;
                while (true) {
                    if (off + 8 > c.page_size) return c.broken(what ++ ": a chain leaves page {d} of {s}", .{ page, seg.segName() });
                    const seg_off = page * c.page_size + off;
                    const addr = try c.slot(what, std.math.cast(u4, i), seg_off);
                    const pointer = c.read(macho.dyld_chained_ptr_64, seg.fileoff + seg_off) orelse return;
                    switch (pointer.kind) {
                        .rebase => {
                            const target: u64 = pointer.per_kind.rebase.target;
                            for (c.segments.items) |other| {
                                if (other.vmaddr == 0 and other.filesize == 0) continue;
                                if (target >= other.vmaddr and target <= other.vmaddr + other.vmsize) break;
                            } else c.fail("the pointer at 0x{x} is rebased and has the value 0x{x}, which is not within the program", .{ addr, target });
                            try c.rebased.put(c.arena, addr, {});
                        },
                        .bind => {
                            const import = pointer.per_kind.bind.ordinal;
                            if (import >= imports.len) return c.broken(what ++ ": the pointer at 0x{x} is import {d} of {d}", .{ addr, import, imports.len });
                            try c.bound.put(c.arena, addr, imports[import]);
                        },
                    }
                    if (pointer.next == 0) break;
                    off += @as(u64, pointer.next) * 4;
                }
            }
        }
    }

    fn uleb(c: *Checker, r: *std.Io.Reader, what: []const u8) Error!u64 {
        return r.takeLeb128(u64) catch return c.broken("{s}: invalid number", .{what});
    }

    /// Every pointer of these sections depends on where the program is.
    fn checkPointerSections(c: *Checker) void {
        for (c.sections.items) |sect| {
            const may_be_zero = switch (sect.type()) {
                macho.S_NON_LAZY_SYMBOL_POINTERS,
                macho.S_LAZY_SYMBOL_POINTERS,
                macho.S_THREAD_LOCAL_VARIABLE_POINTERS,
                macho.S_LITERAL_POINTERS,
                => true,
                macho.S_MOD_INIT_FUNC_POINTERS,
                macho.S_MOD_TERM_FUNC_POINTERS,
                => false,
                else => continue,
            };
            if (sect.size % 8 != 0) c.fail("section {s} has size 0x{x}", .{ sect.sectName(), sect.size });
            var off: u64 = 0;
            while (off + 8 <= sect.size) : (off += 8) {
                const addr = sect.addr + off;
                if (c.rebased.contains(addr) or c.bound.contains(addr)) continue;
                // An absolute symbol, or a weak one that nothing defines.
                if (may_be_zero and c.isAbsolute(sect.offset + off)) continue;
                c.fail("the pointer at 0x{x} in section {s} is not relocated", .{ addr, sect.sectName() });
            }
        }
    }

    fn isAbsolute(c: *Checker, file_off: u64) bool {
        const value = c.read(u64, file_off) orelse return false;
        if (value == 0) return true;
        for (c.segments.items) |seg| {
            if (seg.vmaddr == 0 and seg.filesize == 0) continue;
            if (value >= seg.vmaddr and value < seg.vmaddr + seg.vmsize) return false;
        }
        return true;
    }

    fn checkThreadLocals(c: *Checker) void {
        // dyld copies everything from the first to the last of these for every thread.
        var start: ?u64 = null;
        var end: u64 = 0;
        var alignment: ?u32 = null;
        for (c.sections.items) |sect| switch (sect.type()) {
            macho.S_THREAD_LOCAL_REGULAR, macho.S_THREAD_LOCAL_ZEROFILL => {
                if (start == null) {
                    start = sect.addr;
                } else if (mem.alignForward(u64, end, @as(u64, 1) << @intCast(@min(sect.@"align", 63))) != sect.addr) {
                    c.fail("the contents of thread-local variables are not together: 0x{x}, 0x{x}", .{ end, sect.addr });
                }
                if (alignment) |a| if (a != sect.@"align")
                    c.fail("the sections of thread-local variables have different alignments", .{});
                alignment = sect.@"align";
                end = sect.addr + sect.size;
            },
            else => {},
        };
        for (c.sections.items) |sect| {
            if (sect.type() != macho.S_THREAD_LOCAL_VARIABLES) continue;
            if (sect.size % 24 != 0) c.fail("section {s} has size 0x{x}", .{ sect.sectName(), sect.size });
            var off: u64 = 0;
            while (off + 24 <= sect.size) : (off += 24) {
                const addr = sect.addr + off;
                const bound = c.bound.get(addr);
                if (bound == null or !mem.eql(u8, bound.?, "__tlv_bootstrap"))
                    c.fail("the thread-local variable at 0x{x} is not bound to __tlv_bootstrap", .{addr});
                const key = c.read(u64, sect.offset + off + 8) orelse continue;
                const variable = c.read(u64, sect.offset + off + 16) orelse continue;
                if (key != 0) c.fail("the thread-local variable at 0x{x} has a key", .{addr});
                if (variable > end - (start orelse end)) c.fail("the thread-local variable at 0x{x} has offset 0x{x} of 0x{x}", .{
                    addr, variable, end - (start orelse end),
                });
            }
        }
    }

    fn checkExports(c: *Checker, off: u64, size: u64) Error!void {
        const trie = c.range(off, size) orelse return c.broken("the exports trie ends after the file", .{});
        if (trie.len == 0) {
            if (c.header.filetype == macho.MH_DYLIB) {
                if (c.dysymtab) |dy| if (dy.nextdefsym != 0) c.fail("the library exports nothing", .{});
            }
            return;
        }
        var count: usize = 0;
        try c.checkExportNode(trie, 0, "", 0, &count);
        if (c.dysymtab) |dy| {
            if (count < dy.nextdefsym) c.fail("{d} exports for {d} symbols", .{ count, dy.nextdefsym });
        }
    }

    fn checkExportNode(c: *Checker, trie: []const u8, start: u64, prefix: []const u8, depth: u32, count: *usize) Error!void {
        const what = "exports trie";
        if (start >= trie.len) return c.broken(what ++ ": node 0x{x} of 0x{x}", .{ start, trie.len });
        if (depth > 512) return c.broken(what ++ ": nodes without an end", .{});
        var r: std.Io.Reader = .fixed(trie);
        r.seek = @intCast(start);
        const info_size = try c.uleb(&r, what);
        if (info_size != 0) {
            count.* += 1;
            const info_start = r.seek;
            const flags = try c.uleb(&r, what);
            if (flags & macho.EXPORT_SYMBOL_FLAGS_REEXPORT != 0) {
                _ = try c.uleb(&r, what);
                _ = r.takeSentinel(0) catch return c.broken(what ++ ": a name without an end", .{});
            } else {
                const image_off = try c.uleb(&r, what);
                if (flags & macho.EXPORT_SYMBOL_FLAGS_KIND_MASK != macho.EXPORT_SYMBOL_FLAGS_KIND_ABSOLUTE) {
                    const base = c.findSegment("__TEXT").?.vmaddr;
                    const last = c.segments.items[c.segments.items.len - 1];
                    if (image_off >= last.vmaddr - base) c.fail("'{s}' is exported at offset 0x{x}, outside of the program", .{ prefix, image_off });
                    const is_tlv = if (c.sectionAt(base +% image_off)) |sect|
                        c.sections.items[sect].type() == macho.S_THREAD_LOCAL_VARIABLES
                    else
                        false;
                    if (is_tlv != (flags & macho.EXPORT_SYMBOL_FLAGS_KIND_MASK == macho.EXPORT_SYMBOL_FLAGS_KIND_THREAD_LOCAL))
                        c.fail("'{s}' is exported with flags 0x{x}, and is thread-local: {}", .{ prefix, flags, is_tlv });
                }
                if (flags & macho.EXPORT_SYMBOL_FLAGS_STUB_AND_RESOLVER != 0) _ = try c.uleb(&r, what);
            }
            if (r.seek - info_start != info_size) c.fail(what ++ ": '{s}' has {d} bytes instead of {d}", .{ prefix, r.seek - info_start, info_size });
        }
        const edges = r.takeByte() catch return c.broken(what ++ ": a node without an end", .{});
        for (0..edges) |_| {
            const label = r.takeSentinel(0) catch return c.broken(what ++ ": a name without an end", .{});
            const child = try c.uleb(&r, what);
            try c.checkExportNode(trie, child, try c.arena.print("{s}{s}", .{ prefix, label }), depth + 1, count);
        }
    }

    /// The table that finds the caller of a function: two levels, both in the order of addresses.
    fn checkUnwindInfo(c: *Checker) Error!void {
        const what = "__unwind_info";
        const table = c.textSection(what) orelse return;
        const base = c.findSegment("__TEXT").?.vmaddr;
        const header = readAt(macho.unwind_info_section_header, table, 0) orelse return c.broken(what ++ " is too short", .{});
        if (header.version != 1) return c.broken(what ++ ": version {d}", .{header.version});
        if (header.indexCount == 0) return c.broken(what ++ ": no index", .{});
        const Index = macho.unwind_info_section_header_index_entry;
        var before: ?u32 = null;
        for (0..header.indexCount) |i| {
            const index = readAt(Index, table, header.indexSectionOffset + i * @sizeOf(Index)) orelse return c.broken(what ++ ": the index ends after the section", .{});
            const is_last = i + 1 == header.indexCount;
            if (before) |b| if (index.functionOffset < b or (index.functionOffset == b and !is_last))
                c.fail(what ++ ": page {d} starts at 0x{x}, not after 0x{x}", .{ i, index.functionOffset, b });
            if (is_last) {
                if (index.secondLevelPagesSectionOffset != 0) c.fail(what ++ ": the last page is no end", .{});
                break;
            }
            const next = readAt(Index, table, header.indexSectionOffset + (i + 1) * @sizeOf(Index)) orelse return c.broken(what ++ ": the index ends after the section", .{});
            const page_off = index.secondLevelPagesSectionOffset;
            const kind = readAt(u32, table, page_off) orelse return c.broken(what ++ ": page {d} is after the section", .{i});
            // Both kinds of pages have the same fields up to here.
            const entries_off = readAt(u16, table, page_off + 4) orelse return c.broken(what ++ ": page {d} is after the section", .{i});
            const count = readAt(u16, table, page_off + 6) orelse return c.broken(what ++ ": page {d} is after the section", .{i});
            if (count == 0) c.fail(what ++ ": page {d} is empty", .{i});
            for (0..count) |j| {
                var function: u32 = undefined;
                var encoding: u32 = undefined;
                switch (kind) {
                    2 => {
                        const entry = readAt([2]u32, table, page_off + entries_off + j * 8) orelse return c.broken(what ++ ": page {d} ends after the section", .{i});
                        function = entry[0];
                        encoding = entry[1];
                    },
                    3 => {
                        const entry = readAt(u32, table, page_off + entries_off + j * 4) orelse return c.broken(what ++ ": page {d} ends after the section", .{i});
                        const encodings_off = readAt(u16, table, page_off + 8) orelse unreachable;
                        const encodings_count = readAt(u16, table, page_off + 10) orelse unreachable;
                        const number = entry >> 24;
                        function = index.functionOffset + (entry & 0xff_ffff);
                        encoding = (if (number < header.commonEncodingsArrayCount)
                            readAt(u32, table, header.commonEncodingsArraySectionOffset + number * 4)
                        else if (number - header.commonEncodingsArrayCount < encodings_count)
                            readAt(u32, table, page_off + encodings_off + (number - header.commonEncodingsArrayCount) * 4)
                        else
                            null) orelse return c.broken(what ++ ": encoding {d} of page {d}", .{ number, i });
                    },
                    else => return c.broken(what ++ ": page {d} has kind {d}", .{ i, kind }),
                }
                if (j == 0 and function != index.functionOffset) c.fail(what ++ ": page {d} starts at 0x{x} and its first function at 0x{x}", .{ i, index.functionOffset, function });
                if (before) |b| if (function <= b and !(j == 0 and i == 0))
                    c.fail(what ++ ": function 0x{x} does not come after 0x{x}", .{ function, b });
                if (function >= next.functionOffset) c.fail(what ++ ": function 0x{x} of page {d} belongs to the next, which starts at 0x{x}", .{ function, i, next.functionOffset });
                before = function;
                const sect = c.sectionAt(base + function);
                if (sect == null or !c.sections.items[sect.?].isCode()) c.fail(what ++ ": 0x{x} is not in a section with code", .{base + function});
                if (encoding & 0x4000_0000 != 0 and header.personalityArrayCount == 0) c.fail(what ++ ": 0x{x} has exceptions and nothing to handle them", .{base + function});
                if ((encoding >> 28) & 3 > header.personalityArrayCount) c.fail(what ++ ": 0x{x} has handler {d} of {d}", .{ base + function, (encoding >> 28) & 3, header.personalityArrayCount });
                const dwarf_mode: u32 = if (c.header.cputype == macho.CPU_TYPE_ARM64) 3 else 4;
                if ((encoding >> 24) & 15 == dwarf_mode) try c.checkFrameEntry(base + function, encoding & 0xff_ffff);
            }
        }
    }

    /// The hint may be 0 if the place does not fit.
    fn checkFrameEntry(c: *Checker, function: u64, hint: u32) Error!void {
        const what = "__eh_frame";
        const frames = c.textSection(what) orelse return c.broken("the frame of 0x{x} is described in " ++ what ++ ", which is missing", .{function});
        const section_addr = for (c.sections.items) |sect| {
            if (mem.eql(u8, sect.sectName(), what)) break sect.addr;
        } else unreachable;
        if (hint == 0) return;
        const cie_distance = readAt(u32, frames, hint + 4) orelse return c.broken(what ++ ": no entry at 0x{x}", .{hint});
        if (cie_distance == 0 or cie_distance > hint + 4) return c.broken(what ++ ": 0x{x} is no function", .{hint});
        // Ours and those of other compilers count addresses from where they are, in eight bytes.
        const distance = readAt(u64, frames, hint + 8) orelse return c.broken(what ++ ": no entry at 0x{x}", .{hint});
        if ((section_addr + hint + 8) +% distance != function) c.fail(what ++ ": the entry at 0x{x} is not for 0x{x}", .{ hint, function });
    }

    fn textSection(c: *Checker, name: []const u8) ?[]const u8 {
        for (c.sections.items) |sect| {
            if (mem.eql(u8, sect.segName(), "__TEXT") and mem.eql(u8, sect.sectName(), name)) return c.range(sect.offset, sect.size);
        }
        return null;
    }

    fn readAt(comptime T: type, bytes: []const u8, off: usize) ?T {
        if (off > bytes.len or bytes.len - off < @sizeOf(T)) return null;
        return @as(*align(1) const T, @ptrCast(bytes[off..].ptr)).*;
    }

    fn checkCodeSignature(c: *Checker, cmd: macho.linkedit_data_command) Error!void {
        const signature = c.range(cmd.dataoff, cmd.datasize) orelse return c.broken("the code signature ends after the file", .{});
        if (cmd.dataoff + @as(u64, cmd.datasize) != c.bytes.len) c.fail("the code signature is not the end of the file", .{});
        if (signature.len < 12 or mem.readInt(u32, signature[0..4], .big) != macho.CSMAGIC_EMBEDDED_SIGNATURE)
            return c.broken("invalid code signature", .{});
        const blob_count = mem.readInt(u32, signature[8..12], .big);
        for (0..blob_count) |i| {
            const index_off = 12 + i * 8;
            if (index_off + 8 > signature.len) return c.broken("the code signature is too short", .{});
            if (mem.readInt(u32, signature[index_off..][0..4], .big) != macho.CSSLOT_CODEDIRECTORY) continue;
            const off = mem.readInt(u32, signature[index_off + 4 ..][0..4], .big);
            if (off > signature.len or signature.len - off < @sizeOf(macho.CodeDirectory)) return c.broken("the code directory is too short", .{});
            return c.checkCodeDirectory(cmd.dataoff, signature[off..]);
        }
        c.fail("no code directory in the code signature", .{});
    }

    fn checkCodeDirectory(c: *Checker, signature_off: u64, dir: []const u8) Error!void {
        var cd = @as(*align(1) const macho.CodeDirectory, @ptrCast(dir.ptr)).*;
        mem.byteSwap(macho.CodeDirectory, &cd);
        if (cd.magic != macho.CSMAGIC_CODEDIRECTORY) return c.broken("invalid code directory", .{});
        if (cd.codeLimit != signature_off) c.fail("the signature covers 0x{x} of 0x{x} bytes", .{ cd.codeLimit, signature_off });
        if (cd.hashSize != 32) return c.broken("hashes of {d} bytes", .{cd.hashSize});
        if (cd.pageSize < 12 or cd.pageSize > 14) return c.broken("pages of 2^{d} bytes in the code signature", .{cd.pageSize});
        const page = @as(u64, 1) << @intCast(cd.pageSize);
        const slots = std.math.divCeil(u64, cd.codeLimit, page) catch unreachable;
        if (cd.nCodeSlots != slots) return c.broken("{d} hashes for {d} pages", .{ cd.nCodeSlots, slots });
        if (@as(u64, cd.hashOffset) + slots * 32 > dir.len) return c.broken("the hashes end after the code signature", .{});
        if (c.findSegment("__TEXT")) |text| {
            if (cd.execSegBase != text.fileoff or cd.execSegLimit != text.filesize)
                c.fail("the signature has another __TEXT: 0x{x}, 0x{x}", .{ cd.execSegBase, cd.execSegLimit });
        }
        for (0..@intCast(slots)) |i| {
            const start = i * page;
            const contents = c.range(start, @min(page, cd.codeLimit - start)) orelse return c.broken("the signature covers more than the file", .{});
            var hash: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(contents, &hash, .{});
            if (!mem.eql(u8, &hash, dir[cd.hashOffset + i * 32 ..][0..32])) c.fail("the hash of page {d} is wrong", .{i});
        }
    }

    /// The addresses of functions show whether the linker completed the debug information.
    fn checkDebugInfo(c: *Checker) Error!void {
        for ([_][]const u8{ "__debug_info", "__debug_abbrev", "__debug_line" }) |name| {
            if (c.debugSection(name) == null) c.fail("no contents in {s}", .{name});
        }
        const info_size = if (c.debugSection("__debug_info")) |info| info.len else 0;
        const aranges = c.debugSection("__debug_aranges") orelse return;
        const what = "__debug_aranges";
        var functions: usize = 0;
        var pos: usize = 0;
        while (pos + 12 <= aranges.len) {
            const start = pos;
            var length: u64 = mem.readInt(u32, aranges[pos..][0..4], .little);
            const is_64 = length == 0xffff_ffff;
            pos += 4;
            if (is_64) {
                length = mem.readInt(u64, aranges[pos..][0..8], .little);
                pos += 8;
            }
            if (length > aranges.len - pos) return c.broken(what ++ ": a unit at 0x{x} ends after the section", .{start});
            const end = pos + @as(usize, @intCast(length));
            if (length < 8 or (is_64 and length < 12)) {
                pos = end;
                continue;
            }
            const version = mem.readInt(u16, aranges[pos..][0..2], .little);
            if (version != 2) return c.broken(what ++ ": version {d} at 0x{x}", .{ version, start });
            const info_off: u64 = if (is_64)
                mem.readInt(u64, aranges[pos + 2 ..][0..8], .little)
            else
                mem.readInt(u32, aranges[pos + 2 ..][0..4], .little);
            if (info_off >= info_size) c.fail(what ++ ": unit at 0x{x} of 0x{x}", .{ info_off, info_size });
            pos += if (is_64) 12 else 8;
            pos = start + mem.alignForward(usize, pos - start, 16);
            while (pos + 16 <= end) : (pos += 16) {
                const addr = mem.readInt(u64, aranges[pos..][0..8], .little);
                const len = mem.readInt(u64, aranges[pos + 8 ..][0..8], .little);
                if (len == 0) continue;
                functions += 1;
                const sect = c.sectionAt(addr);
                if (sect == null or !c.sections.items[sect.?].isCode()) c.fail(what ++ ": 0x{x} is not in a section with code", .{addr});
            }
            pos = end;
        }
        if (functions == 0) c.fail(what ++ " has no functions", .{});
    }

    fn debugSection(c: *Checker, name: []const u8) ?[]const u8 {
        for (c.sections.items) |sect| {
            if (!mem.eql(u8, sect.segName(), "__DWARF") or !mem.eql(u8, sect.sectName(), name)) continue;
            if (sect.size == 0) return null;
            return c.range(sect.offset, sect.size);
        }
        return null;
    }

    fn checkObject(c: *Checker) Error!void {
        try c.checkSymtab();
        const nsyms = c.symtab.?.nsyms;
        const is_arm64 = c.header.cputype == macho.CPU_TYPE_ARM64;
        const headers_end = @sizeOf(macho.mach_header_64) + @as(u64, c.header.sizeofcmds);
        for (c.sections.items, 0..) |sect, i| {
            const name = sect.sectName();
            if (sect.addr % (@as(u64, 1) << @intCast(@min(sect.@"align", 63))) != 0) c.fail("section {s} at 0x{x} is not aligned", .{ name, sect.addr });
            if (sect.isZerofill() and sect.nreloc != 0) c.fail("zero-filled section {s} has relocations", .{name});
            for (c.sections.items[0..i]) |other| {
                if (sect.size == 0 or other.size == 0) continue;
                if (sect.addr < other.addr + other.size and other.addr < sect.addr + sect.size)
                    c.fail("sections {s} and {s} have the same addresses", .{ name, other.sectName() });
                if (sect.isZerofill() or other.isZerofill()) continue;
                if (sect.offset < other.offset + other.size and other.offset < sect.offset + sect.size)
                    c.fail("sections {s} and {s} have the same contents", .{ name, other.sectName() });
            }
            if (sect.isZerofill() or sect.size == 0) continue;
            if (sect.offset < headers_end) c.fail("section {s} overlaps the load commands", .{name});
            if (c.range(sect.offset, sect.size) == null) return c.broken("section {s} ends after the file", .{name});
            if (c.range(sect.reloff, @as(u64, sect.nreloc) * 8) == null) return c.broken("the relocations of section {s} end after the file", .{name});

            var expected: ?u4 = null;
            for (0..sect.nreloc) |j| {
                const rel = c.read(macho.relocation_info, sect.reloff + j * 8).?;
                // SUBTRACTOR and ADDEND come in front of the relocation they change.
                if (expected == 0 and rel.r_type != 0) c.fail("relocation {d} of section {s} is no pointer and comes after a subtractor", .{ j, name });
                const is_addend = is_arm64 and rel.r_type == @backingInt(macho.reloc_type_arm64.ARM64_RELOC_ADDEND);
                const subtractor: u4 = if (is_arm64)
                    @backingInt(macho.reloc_type_arm64.ARM64_RELOC_SUBTRACTOR)
                else
                    @backingInt(macho.reloc_type_x86_64.X86_64_RELOC_SUBTRACTOR);
                expected = if (rel.r_type == subtractor) 0 else null;
                if (rel.r_address < 0 or @as(u64, @intCast(rel.r_address)) + (@as(u64, 1) << rel.r_length) > sect.size)
                    c.fail("relocation {d} of section {s} is at 0x{x} of 0x{x}", .{ j, name, rel.r_address, sect.size });
                if (is_addend) {
                    if (j + 1 == sect.nreloc) c.fail("the last relocation of section {s} is an addend", .{name});
                    continue;
                }
                if (rel.r_extern == 1) {
                    if (rel.r_symbolnum >= nsyms) c.fail("relocation {d} of section {s} has symbol {d} of {d}", .{ j, name, rel.r_symbolnum, nsyms });
                } else if (rel.r_symbolnum == 0 or rel.r_symbolnum > c.sections.items.len) {
                    c.fail("relocation {d} of section {s} has section {d} of {d}", .{ j, name, rel.r_symbolnum, c.sections.items.len });
                }
            }
            if (expected != null) c.fail("the last relocation of section {s} is a subtractor", .{name});
        }
    }

    fn findSegment(c: *const Checker, name: []const u8) ?macho.segment_command_64 {
        for (c.segments.items) |seg| {
            if (mem.eql(u8, seg.segName(), name)) return seg;
        }
        return null;
    }

    fn sectionAt(c: *const Checker, addr: u64) ?usize {
        for (c.sections.items, 0..) |sect, i| {
            if (addr >= sect.addr and addr - sect.addr < sect.size) return i;
        }
        return null;
    }
};

const TestImage = struct {
    segments: [3]macho.segment_command_64,
    rebase: [8]u8,

    fn segment(name: []const u8, vmaddr: u64, fileoff: u64, prot: macho.vm_prot_t) macho.segment_command_64 {
        var seg: macho.segment_command_64 = .{
            .cmdsize = @sizeOf(macho.segment_command_64),
            .segname = @splat(0),
            .vmaddr = vmaddr,
            .vmsize = 0x1000,
            .fileoff = fileoff,
            .filesize = 0x1000,
            .initprot = prot,
            .maxprot = prot,
        };
        @memcpy(seg.segname[0..name.len], name);
        return seg;
    }

    const good: TestImage = .{
        .segments = .{
            segment("__TEXT", 0, 0, .{ .READ = true, .EXEC = true }),
            segment("__DATA", 0x1000, 0x1000, .{ .READ = true, .WRITE = true }),
            segment("__LINKEDIT", 0x2000, 0x2000, .{ .READ = true }),
        },
        // A pointer at the start of segment 1.
        .rebase = .{ 0x11, 0x21, 0x00, 0x51, 0x00, 0, 0, 0 },
    };

    fn checker(image: *const TestImage, arena: Allocator) !Checker {
        const bytes = try arena.alloc(u8, 0x3000);
        @memset(bytes, 0);
        @memcpy(bytes[0x2000..][0..8], &image.rebase);
        var c: Checker = .{ .arena = arena, .name = "test", .bytes = bytes, .page_size = 0x1000, .segment_alignment = 0x1000 };
        // Counts as well, without the messages.
        c.failures = 1000;
        try c.segments.appendSlice(arena, &image.segments);
        var data: macho.section_64 = .{ .sectname = @splat(0), .segname = @splat(0), .addr = 0x1000, .size = 0x10, .offset = 0x1000, .@"align" = 3 };
        @memcpy(data.sectname[0..6], "__data");
        @memcpy(data.segname[0..6], "__DATA");
        try c.sections.append(arena, data);
        try c.section_segments.append(arena, 1);
        return c;
    }

    fn failures(image: TestImage) !usize {
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        var c = try image.checker(arena_state.allocator());
        c.checkSegmentOrder();
        c.checkSegments() catch {};
        c.checkSections();
        c.checkRebases(.{ .rebase_off = 0x2000, .rebase_size = 8 }) catch {};
        return c.failures - 1000;
    }
};

test "segments and pointers of a valid file" {
    try std.testing.expectEqual(0, try TestImage.good.failures());
}

test "segments that dyld refuses" {
    var image = TestImage.good;
    // In the order of the file, but not of the addresses.
    image.segments[1].vmaddr = 0x5000;
    try std.testing.expect(try image.failures() != 0);

    image = TestImage.good;
    image.segments[0].fileoff = 0x800;
    try std.testing.expect(try image.failures() != 0);

    image = TestImage.good;
    image.segments[1].vmsize = 0x2000;
    try std.testing.expectEqual(1, try image.failures());
}

test "pointers that dyld cannot change" {
    var image = TestImage.good;
    // In __TEXT.
    image.rebase[1] = 0x20;
    try std.testing.expect(try image.failures() != 0);

    image = TestImage.good;
    // The same twice.
    image.rebase = .{ 0x11, 0x21, 0x00, 0x51, 0x21, 0x00, 0x51, 0x00 };
    try std.testing.expectEqual(1, try image.failures());

    image = TestImage.good;
    // After the end of the segment.
    image.rebase = .{ 0x11, 0x21, 0xfc, 0x1f, 0x51, 0x00, 0, 0 };
    try std.testing.expect(try image.failures() != 0);
}

test "chained fixups" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var c = try TestImage.good.checker(arena);
    c.dylib_count = 1;
    const bytes = try arena.dupe(u8, c.bytes);
    c.bytes = bytes;
    const blob = bytes[0x2000..];
    // The header: starts at 32, one import at 80, its name at 84.
    for ([_]u32{ 0, 32, 80, 84, 1, 1, 0 }, 0..) |value, i| mem.writeInt(u32, blob[i * 4 ..][0..4], value, .little);
    // Three segments, of which the second has pointers.
    mem.writeInt(u32, blob[32..36], 3, .little);
    mem.writeInt(u32, blob[40..44], 24, .little);
    mem.writeInt(u32, blob[56..60], 24, .little);
    mem.writeInt(u16, blob[60..62], 0x1000, .little);
    mem.writeInt(u16, blob[62..64], 2, .little);
    mem.writeInt(u64, blob[64..72], 0x1000, .little);
    mem.writeInt(u16, blob[76..78], 1, .little);
    mem.writeInt(u16, blob[78..80], 0, .little);
    // Library 1, name 1.
    mem.writeInt(u32, blob[80..84], 1 | (1 << 9), .little);
    @memcpy(blob[84..90], "\x00_foo\x00");
    // A pointer to 0x1008, two units before one to the symbol.
    mem.writeInt(u64, bytes[0x1000..0x1008], 0x1008 | (2 << 51), .little);
    mem.writeInt(u64, bytes[0x1008..0x1010], 1 << 63, .little);

    const cmd: macho.linkedit_data_command = .{ .cmd = .DYLD_CHAINED_FIXUPS, .dataoff = 0x2000, .datasize = 96 };
    try c.checkChains(cmd);
    try std.testing.expectEqual(1000, c.failures);
    try std.testing.expect(c.rebased.contains(0x1000));
    try std.testing.expectEqualStrings("_foo", c.bound.get(0x1008).?);

    // The second pointer is not within the page.
    mem.writeInt(u64, bytes[0x1000..0x1008], 0x1008 | (0x3ff << 51), .little);
    c.rebased.clearRetainingCapacity();
    try std.testing.expectError(error.Broken, c.checkChains(cmd));
}

test "files that are something else" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var c: Checker = .{ .arena = arena_state.allocator(), .name = "test", .bytes = "\x7fELF", .failures = 1000 };
    try std.testing.expectError(error.Broken, c.check());
    try std.testing.expectEqual(1001, c.failures);
}
