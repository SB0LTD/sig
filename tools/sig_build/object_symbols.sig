//! The global symbols a relocatable object file defines.
//!
//! An object compiled for a CPU feature level above the baseline is linked
//! into a portable executable next to baseline code. Every global symbol it
//! defines takes part in symbol resolution for the whole link: if a v4 object
//! defined `memcpy` (compiler-rt) or any other shared helper, the linker could
//! pick that copy for baseline callers, and the program would fault on a
//! processor without AVX-512. So a level object may define exactly its
//! level-suffixed entry points and nothing else. `scan` reads the symbol table
//! (ELF64, COFF and Mach-O 64, little-endian) and reports each defined global
//! so the object step can refuse an object that breaks the rule.
//!
//! "Defined global" means: visible to the static linker from other objects
//! and given a definition here. Weak, common, absolute and private-external
//! definitions count; local symbols and undefined references do not.
//!
//! Fixed buffers only: the file is read in bounded chunks through `Source`.

const sig = @import("sig");
const sig_io = sig.io;

/// Symbol names are reported up to this many bytes; a longer name is cut and
/// flagged in `Symbol.truncated`.
pub const MAX_SYMBOL_NAME = 256;

pub const Format = enum { elf64, coff, macho64 };

pub const Error = error{
    /// The file could not be read at an offset its own headers point to.
    Unreadable,
    /// Not a little-endian ELF64, COFF or Mach-O 64 relocatable object.
    UnknownFormat,
    /// The headers contradict each other.
    Malformed,
};

/// Random-access bytes of an object file.
pub const Source = struct {
    context: *anyopaque,
    /// Fill `buffer` from `offset`; false when that range is not readable.
    read_at: *const fn (context: *anyopaque, offset: u64, buffer: []u8) bool,

    fn read(self: Source, offset: u64, buffer: []u8) Error!void {
        if (!self.read_at(self.context, offset, buffer)) return error.Unreadable;
    }
};

pub const Symbol = struct {
    name: []const u8,
    truncated: bool,
};

pub const Visitor = struct {
    context: *anyopaque,
    defined_global: *const fn (context: *anyopaque, symbol: Symbol) void,
};

fn le16(bytes: []const u8) u16 {
    return @as(u16, bytes[0]) | (@as(u16, bytes[1]) << 8);
}

fn le32(bytes: []const u8) u32 {
    return @as(u32, le16(bytes[0..2])) | (@as(u32, le16(bytes[2..4])) << 16);
}

fn le64(bytes: []const u8) u64 {
    return @as(u64, le32(bytes[0..4])) | (@as(u64, le32(bytes[4..8])) << 32);
}

/// Report the NUL-terminated name at `offset`, reading no further than `end`.
fn visitName(source: Source, offset: u64, end: u64, visitor: Visitor) Error!void {
    if (offset >= end) return error.Malformed;
    var buffer: [MAX_SYMBOL_NAME]u8 = undefined;
    const available: usize = @intCast(@min(end - offset, MAX_SYMBOL_NAME));
    try source.read(offset, buffer[0..available]);
    var len: usize = 0;
    while (len < available and buffer[len] != 0) len += 1;
    visitor.defined_global(visitor.context, .{
        .name = buffer[0..len],
        .truncated = len == available and offset + available < end,
    });
}

/// Report every defined global symbol of the object in `source`. Returns the
/// object's format.
pub fn scan(source: Source, visitor: Visitor) Error!Format {
    var magic: [8]u8 = undefined;
    try source.read(0, &magic);
    if (magic[0] == 0x7f and magic[1] == 'E' and magic[2] == 'L' and magic[3] == 'F') {
        // 64-bit, little-endian only.
        if (magic[4] != 2 or magic[5] != 1) return error.UnknownFormat;
        try scanElf64(source, visitor);
        return .elf64;
    }
    if (le32(magic[0..4]) == 0xfeedfacf) {
        try scanMacho64(source, visitor);
        return .macho64;
    }
    const machine = le16(magic[0..2]);
    if (machine == 0x8664 or machine == 0xaa64) {
        try scanCoff(source, visitor, false);
        return .coff;
    }
    // "Big object" COFF: an anonymous header (machine 0, 0xffff) of version 2
    // or later, then the real machine.
    if (machine == 0 and le16(magic[2..4]) == 0xffff and le16(magic[4..6]) >= 2) {
        const big_machine = le16(magic[6..8]);
        if (big_machine == 0x8664 or big_machine == 0xaa64) {
            try scanCoff(source, visitor, true);
            return .coff;
        }
    }
    return error.UnknownFormat;
}

fn scanElf64(source: Source, visitor: Visitor) Error!void {
    const SHT_SYMTAB = 2;
    const SHN_UNDEF = 0;
    const STB_LOCAL = 0;
    const section_header_size = 64;
    const symbol_size = 24;

    var header: [64]u8 = undefined;
    try source.read(0, &header);
    const section_offset = le64(header[0x28..0x30]);
    if (section_offset == 0) return; // no sections: no symbols
    if (le16(header[0x3a..0x3c]) != section_header_size) return error.Malformed;
    var section_count: u64 = le16(header[0x3c..0x3e]);
    var section: [section_header_size]u8 = undefined;
    if (section_count == 0) {
        // More than 0xff00 sections: the count is in section 0's size field.
        try source.read(section_offset, &section);
        section_count = le64(section[32..40]);
    }

    var index: u64 = 0;
    while (index < section_count) : (index += 1) {
        try source.read(section_offset + index * section_header_size, &section);
        if (le32(section[4..8]) != SHT_SYMTAB) continue;
        const table_offset = le64(section[24..32]);
        const table_size = le64(section[32..40]);
        const strings_index: u64 = le32(section[40..44]);
        // sh_info of a symbol table: index of its first non-local symbol.
        const first_global: u64 = le32(section[44..48]);
        if (le64(section[56..64]) != symbol_size or strings_index >= section_count) return error.Malformed;

        var strings: [section_header_size]u8 = undefined;
        try source.read(section_offset + strings_index * section_header_size, &strings);
        const strings_offset = le64(strings[24..32]);
        const strings_end = strings_offset + le64(strings[32..40]);

        const symbol_count = table_size / symbol_size;
        var chunk: [symbol_size * 256]u8 = undefined;
        var symbol_index = @min(first_global, symbol_count);
        while (symbol_index < symbol_count) {
            const batch: usize = @intCast(@min(symbol_count - symbol_index, chunk.len / symbol_size));
            try source.read(table_offset + symbol_index * symbol_size, chunk[0 .. batch * symbol_size]);
            for (0..batch) |slot| {
                const symbol = chunk[slot * symbol_size ..][0..symbol_size];
                const binding = symbol[4] >> 4;
                const defined_in = le16(symbol[6..8]);
                if (binding == STB_LOCAL or defined_in == SHN_UNDEF) continue;
                try visitName(source, strings_offset + le32(symbol[0..4]), strings_end, visitor);
            }
            symbol_index += batch;
        }
    }
}

fn scanCoff(source: Source, visitor: Visitor, big: bool) Error!void {
    const IMAGE_SYM_CLASS_EXTERNAL = 2;
    const IMAGE_SYM_CLASS_WEAK_EXTERNAL = 105;

    var header: [56]u8 = undefined;
    try source.read(0, if (big) header[0..56] else header[0..20]);
    const table_offset: u64 = if (big) le32(header[48..52]) else le32(header[8..12]);
    const symbol_count: u64 = if (big) le32(header[52..56]) else le32(header[12..16]);
    if (table_offset == 0 or symbol_count == 0) return;
    const symbol_size: usize = if (big) 20 else 18;
    // The string table follows the symbol table; its first four bytes are its
    // own size, and long names are offsets from its start.
    const strings_offset = table_offset + symbol_count * symbol_size;
    var strings_size: [4]u8 = undefined;
    try source.read(strings_offset, &strings_size);
    const strings_end = strings_offset + le32(&strings_size);

    var chunk: [20 * 360]u8 = undefined; // a whole number of 18- and 20-byte records
    const per_chunk = chunk.len / symbol_size;
    var symbol_index: u64 = 0;
    var skip_auxiliary: u64 = 0;
    while (symbol_index < symbol_count) {
        const batch: usize = @intCast(@min(symbol_count - symbol_index, per_chunk));
        try source.read(table_offset + symbol_index * symbol_size, chunk[0 .. batch * symbol_size]);
        for (0..batch) |slot| {
            if (skip_auxiliary > 0) {
                skip_auxiliary -= 1;
                continue;
            }
            const symbol = chunk[slot * symbol_size ..][0..symbol_size];
            const value = le32(symbol[8..12]);
            const section_number: i32 = if (big)
                @bitCast(le32(symbol[12..16]))
            else
                @as(i16, @bitCast(le16(symbol[12..14])));
            const storage_class = symbol[symbol_size - 2];
            skip_auxiliary = symbol[symbol_size - 1];

            const defined = switch (storage_class) {
                // In a section, absolute (-1), or common (no section, a size).
                IMAGE_SYM_CLASS_EXTERNAL => section_number != 0 or value != 0,
                // A weak definition: resolves to its default unless overridden.
                IMAGE_SYM_CLASS_WEAK_EXTERNAL => true,
                else => false,
            };
            if (!defined) continue;

            if (le32(symbol[0..4]) == 0) {
                try visitName(source, strings_offset + le32(symbol[4..8]), strings_end, visitor);
            } else {
                var len: usize = 0;
                while (len < 8 and symbol[len] != 0) len += 1;
                visitor.defined_global(visitor.context, .{ .name = symbol[0..len], .truncated = false });
            }
        }
        symbol_index += batch;
    }
}

fn scanMacho64(source: Source, visitor: Visitor) Error!void {
    const LC_SYMTAB = 2;
    const N_STAB = 0xe0;
    const N_TYPE = 0x0e;
    const N_EXT = 0x01;
    const N_UNDF = 0x0;
    const symbol_size = 16;

    var header: [32]u8 = undefined;
    try source.read(0, &header);
    const command_count = le32(header[16..20]);
    var command_offset: u64 = 32;
    var command_index: u32 = 0;
    while (command_index < command_count) : (command_index += 1) {
        var command: [24]u8 = undefined;
        try source.read(command_offset, command[0..8]);
        const command_size = le32(command[4..8]);
        if (command_size < 8) return error.Malformed;
        if (le32(command[0..4]) == LC_SYMTAB) {
            if (command_size < 24) return error.Malformed;
            try source.read(command_offset, &command);
            const table_offset: u64 = le32(command[8..12]);
            const symbol_count: u64 = le32(command[12..16]);
            const strings_offset: u64 = le32(command[16..20]);
            const strings_end = strings_offset + le32(command[20..24]);

            var chunk: [symbol_size * 256]u8 = undefined;
            var symbol_index: u64 = 0;
            while (symbol_index < symbol_count) {
                const batch: usize = @intCast(@min(symbol_count - symbol_index, chunk.len / symbol_size));
                try source.read(table_offset + symbol_index * symbol_size, chunk[0 .. batch * symbol_size]);
                for (0..batch) |slot| {
                    const symbol = chunk[slot * symbol_size ..][0..symbol_size];
                    const kind = symbol[4];
                    if (kind & N_STAB != 0 or kind & N_EXT == 0) continue; // debug entry or local
                    // Undefined with a value is a common symbol: a definition.
                    if (kind & N_TYPE == N_UNDF and le64(symbol[8..16]) == 0) continue;
                    try visitName(source, strings_offset + le32(symbol[0..4]), strings_end, visitor);
                }
                symbol_index += batch;
            }
        }
        command_offset += command_size;
    }
}

// ── Checking a level object ─────────────────────────────────────────────────

pub const Check = struct {
    format: Format = .elf64,
    /// Defined global symbols in the object.
    defined: u32 = 0,
    /// How many of them do not end in the required suffix.
    foreign: u32 = 0,
    /// The first such symbol.
    first_foreign: [MAX_SYMBOL_NAME]u8 = undefined,
    first_foreign_len: usize = 0,

    pub fn firstForeign(self: *const Check) []const u8 {
        return self.first_foreign[0..self.first_foreign_len];
    }
};

const Suffix_Check = struct {
    suffix: []const u8,
    result: *Check,

    fn visit(context: *anyopaque, symbol: Symbol) void {
        const self: *Suffix_Check = @ptrCast(@alignCast(context));
        self.result.defined += 1;
        const name = symbol.name;
        const matches = !symbol.truncated and name.len > self.suffix.len and
            sig.mem.eql(u8, name[name.len - self.suffix.len ..], self.suffix);
        if (matches) return;
        if (self.result.foreign == 0) {
            @memcpy(self.result.first_foreign[0..name.len], name);
            self.result.first_foreign_len = name.len;
        }
        self.result.foreign += 1;
    }
};

/// Count the defined globals of the object in `source` and those whose name
/// does not end in `suffix` (for a level object: "_" ++ level name).
pub fn checkSuffix(source: Source, suffix: []const u8) Error!Check {
    var result: Check = .{};
    var state: Suffix_Check = .{ .suffix = suffix, .result = &result };
    result.format = try scan(source, .{ .context = &state, .defined_global = &Suffix_Check.visit });
    return result;
}

const File_Source = struct {
    file: sig_io.File,
    io: sig_io.Io,

    fn readAt(context: *anyopaque, offset: u64, buffer: []u8) bool {
        const self: *File_Source = @ptrCast(@alignCast(context));
        self.file.seekTo(self.io, offset) catch return false;
        var reader = self.file.reader(self.io, &.{});
        var filled: usize = 0;
        while (filled < buffer.len) {
            const n = reader.interface.readSliceShort(buffer[filled..]) catch return false;
            if (n == 0) return false;
            filled += n;
        }
        return true;
    }
};

/// `checkSuffix` on the object file at `path`.
pub fn checkFile(io: sig_io.Io, path: []const u8, suffix: []const u8) Error!Check {
    var state: File_Source = .{ .file = sig_io.Dir.cwd().openFile(io, path, .{}) catch return error.Unreadable, .io = io };
    defer state.file.close(io);
    return checkSuffix(.{ .context = &state, .read_at = &File_Source.readAt }, suffix);
}

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = @import("std").testing;

const Memory_Source = struct {
    bytes: []const u8,

    fn readAt(context: *anyopaque, offset: u64, buffer: []u8) bool {
        const self: *Memory_Source = @ptrCast(@alignCast(context));
        if (offset > self.bytes.len or buffer.len > self.bytes.len - offset) return false;
        @memcpy(buffer, self.bytes[@intCast(offset)..][0..buffer.len]);
        return true;
    }

    fn source(self: *Memory_Source) Source {
        return .{ .context = self, .read_at = &readAt };
    }
};

const Collected = struct {
    names: [16][MAX_SYMBOL_NAME]u8 = undefined,
    lens: [16]usize = @splat(0),
    count: usize = 0,

    fn visit(context: *anyopaque, symbol: Symbol) void {
        const self: *Collected = @ptrCast(@alignCast(context));
        if (self.count == self.names.len) return;
        @memcpy(self.names[self.count][0..symbol.name.len], symbol.name);
        self.lens[self.count] = symbol.name.len;
        self.count += 1;
    }

    fn visitor(self: *Collected) Visitor {
        return .{ .context = self, .defined_global = &visit };
    }

    fn expect(self: *const Collected, expected: []const []const u8) !void {
        try testing.expectEqual(expected.len, self.count);
        for (expected, 0..) |name, i| try testing.expectEqualStrings(name, self.names[i][0..self.lens[i]]);
    }
};

fn put16(bytes: []u8, value: u16) void {
    bytes[0] = @truncate(value);
    bytes[1] = @truncate(value >> 8);
}

fn put32(bytes: []u8, value: u32) void {
    put16(bytes[0..2], @truncate(value));
    put16(bytes[2..4], @truncate(value >> 16));
}

fn put64(bytes: []u8, value: u64) void {
    put32(bytes[0..4], @truncate(value));
    put32(bytes[4..8], @truncate(value >> 32));
}

/// Append `name` and its NUL to a string table; returns the name's offset.
fn putName(table: []u8, len: *usize, name: []const u8) u32 {
    const offset = len.*;
    @memcpy(table[offset..][0..name.len], name);
    table[offset + name.len] = 0;
    len.* = offset + name.len + 1;
    return @intCast(offset);
}

const Elf_Symbol = struct { name: []const u8, binding: u8, section: u16 };

/// A minimal ELF64 object: header, symbols, strings, three section headers.
fn buildElf(out: []u8, symbols: []const Elf_Symbol, first_global: u32) []const u8 {
    @memset(out, 0);
    const symbols_offset = 64;
    const strings_offset = symbols_offset + symbols.len * 24;
    var strings_len: usize = 1; // offset 0 is the empty name
    for (symbols, 0..) |symbol, i| {
        const entry = out[symbols_offset + i * 24 ..][0..24];
        put32(entry[0..4], if (symbol.name.len == 0) 0 else putName(out[strings_offset..], &strings_len, symbol.name));
        entry[4] = symbol.binding << 4;
        put16(entry[6..8], symbol.section);
    }
    const sections_offset = strings_offset + strings_len;
    @memcpy(out[0..6], "\x7fELF\x02\x01");
    put64(out[0x28..0x30], sections_offset);
    put16(out[0x3a..0x3c], 64);
    put16(out[0x3c..0x3e], 3);
    const symtab = out[sections_offset + 64 ..][0..64];
    put32(symtab[4..8], 2); // SHT_SYMTAB
    put64(symtab[24..32], symbols_offset);
    put64(symtab[32..40], symbols.len * 24);
    put32(symtab[40..44], 2); // its strings: section 2
    put32(symtab[44..48], first_global);
    put64(symtab[56..64], 24);
    const strtab = out[sections_offset + 128 ..][0..64];
    put32(strtab[4..8], 3); // SHT_STRTAB
    put64(strtab[24..32], strings_offset);
    put64(strtab[32..40], strings_len);
    return out[0 .. sections_offset + 3 * 64];
}

test "ELF: defined global, weak and common symbols are reported; locals and references are not" {
    var buffer: [1024]u8 = undefined;
    const object = buildElf(&buffer, &.{
        .{ .name = "", .binding = 0, .section = 0 },
        .{ .name = "local_helper", .binding = 0, .section = 1 },
        .{ .name = "masked_sum_v3", .binding = 1, .section = 1 },
        .{ .name = "memcpy", .binding = 2, .section = 1 }, // weak definition
        .{ .name = "memset", .binding = 1, .section = 0 }, // undefined reference
        .{ .name = "shared_table", .binding = 1, .section = 0xfff2 }, // common
    }, 2);
    var memory: Memory_Source = .{ .bytes = object };
    var collected: Collected = .{};
    try testing.expectEqual(Format.elf64, try scan(memory.source(), collected.visitor()));
    try collected.expect(&.{ "masked_sum_v3", "memcpy", "shared_table" });

    const check = try checkSuffix(memory.source(), "_v3");
    try testing.expectEqual(@as(u32, 3), check.defined);
    try testing.expectEqual(@as(u32, 2), check.foreign);
    try testing.expectEqualStrings("memcpy", check.firstForeign());
}

test "ELF: an object that defines only its level entry points passes" {
    var buffer: [1024]u8 = undefined;
    const object = buildElf(&buffer, &.{
        .{ .name = "", .binding = 0, .section = 0 },
        .{ .name = "masked_sum_v4", .binding = 1, .section = 1 },
        .{ .name = "top_k_v4", .binding = 1, .section = 1 },
        .{ .name = "memcpy", .binding = 1, .section = 0 },
    }, 1);
    var memory: Memory_Source = .{ .bytes = object };
    const check = try checkSuffix(memory.source(), "_v4");
    try testing.expectEqual(@as(u32, 2), check.defined);
    try testing.expectEqual(@as(u32, 0), check.foreign);
    // The suffix must be the level's own: a v3 entry point in a v4 object is foreign.
    const wrong = try checkSuffix(memory.source(), "_v3");
    try testing.expectEqual(@as(u32, 2), wrong.foreign);
    // A symbol that is only the suffix has no entry-point name in front of it.
    try testing.expectEqual(@as(u32, 2), (try checkSuffix(memory.source(), "masked_sum_v4")).foreign);
}

const Coff_Symbol = struct { name: []const u8, section: i16, value: u32 = 0, class: u8, auxiliary: u8 = 0 };

fn buildCoff(out: []u8, big: bool, symbols: []const Coff_Symbol) []const u8 {
    @memset(out, 0);
    const header_size: usize = if (big) 56 else 20;
    const symbol_size: usize = if (big) 20 else 18;
    var record_count: usize = 0;
    for (symbols) |symbol| record_count += 1 + @as(usize, symbol.auxiliary);
    const strings_offset = header_size + record_count * symbol_size;
    var strings_len: usize = 4;
    var record: usize = 0;
    for (symbols) |symbol| {
        const entry = out[header_size + record * symbol_size ..][0..symbol_size];
        if (symbol.name.len <= 8) {
            @memcpy(entry[0..symbol.name.len], symbol.name);
        } else {
            put32(entry[4..8], putName(out[strings_offset..], &strings_len, symbol.name));
        }
        put32(entry[8..12], symbol.value);
        if (big) put32(entry[12..16], @bitCast(@as(i32, symbol.section))) else put16(entry[12..14], @bitCast(symbol.section));
        entry[symbol_size - 2] = symbol.class;
        entry[symbol_size - 1] = symbol.auxiliary;
        // Auxiliary records hold arbitrary bytes: make them look like an
        // external definition so a reader that does not skip them reports one.
        for (0..symbol.auxiliary) |aux| {
            const aux_entry = out[header_size + (record + 1 + aux) * symbol_size ..][0..symbol_size];
            @memcpy(aux_entry[0..6], "auxsym");
            if (big) put32(aux_entry[12..16], 1) else put16(aux_entry[12..14], 1);
            aux_entry[symbol_size - 2] = 2;
        }
        record += 1 + @as(usize, symbol.auxiliary);
    }
    put32(out[strings_offset..][0..4], @intCast(strings_len));
    if (big) {
        put16(out[2..4], 0xffff);
        put16(out[4..6], 2);
        put16(out[6..8], 0x8664);
        put32(out[48..52], @intCast(header_size));
        put32(out[52..56], @intCast(record_count));
    } else {
        put16(out[0..2], 0x8664);
        put32(out[8..12], @intCast(header_size));
        put32(out[12..16], @intCast(record_count));
    }
    return out[0 .. strings_offset + strings_len];
}

const coff_symbols = [_]Coff_Symbol{
    .{ .name = ".text", .section = 1, .class = 3, .auxiliary = 1 }, // static section symbol
    .{ .name = "masked_sum_baseline", .section = 1, .class = 2 }, // long name: string table
    .{ .name = "sum_v2", .section = 1, .class = 2 }, // short name: inline
    .{ .name = "memcpy", .section = 0, .class = 2 }, // undefined reference
    .{ .name = "_fltused", .section = -1, .class = 2 }, // absolute definition
    .{ .name = "common_table", .section = 0, .value = 64, .class = 2 }, // common
    .{ .name = "weak_helper", .section = 0, .class = 105, .auxiliary = 1 },
    .{ .name = "static_fn", .section = 1, .class = 3 },
};

test "COFF: external definitions are reported; auxiliary records and references are skipped" {
    var buffer: [1024]u8 = undefined;
    const object = buildCoff(&buffer, false, &coff_symbols);
    var memory: Memory_Source = .{ .bytes = object };
    var collected: Collected = .{};
    try testing.expectEqual(Format.coff, try scan(memory.source(), collected.visitor()));
    try collected.expect(&.{ "masked_sum_baseline", "sum_v2", "_fltused", "common_table", "weak_helper" });
    const check = try checkSuffix(memory.source(), "_baseline");
    try testing.expectEqual(@as(u32, 4), check.foreign);
    try testing.expectEqualStrings("sum_v2", check.firstForeign());
}

test "COFF big objects use 20-byte symbol records" {
    var buffer: [1024]u8 = undefined;
    const object = buildCoff(&buffer, true, &coff_symbols);
    var memory: Memory_Source = .{ .bytes = object };
    var collected: Collected = .{};
    try testing.expectEqual(Format.coff, try scan(memory.source(), collected.visitor()));
    try collected.expect(&.{ "masked_sum_baseline", "sum_v2", "_fltused", "common_table", "weak_helper" });
}

const Macho_Symbol = struct { name: []const u8, kind: u8, value: u64 = 0 };

fn buildMacho(out: []u8, symbols: []const Macho_Symbol) []const u8 {
    @memset(out, 0);
    // Header, one unrelated load command, then LC_SYMTAB.
    const first_command = 32;
    const symtab_command = first_command + 16;
    const symbols_offset = symtab_command + 24;
    const strings_offset = symbols_offset + symbols.len * 16;
    var strings_len: usize = 1;
    for (symbols, 0..) |symbol, i| {
        const entry = out[symbols_offset + i * 16 ..][0..16];
        put32(entry[0..4], putName(out[strings_offset..], &strings_len, symbol.name));
        entry[4] = symbol.kind;
        put64(entry[8..16], symbol.value);
    }
    put32(out[0..4], 0xfeedfacf);
    put32(out[16..20], 2);
    put32(out[first_command..][0..4], 0x32); // LC_BUILD_VERSION
    put32(out[first_command + 4 ..][0..4], 16);
    put32(out[symtab_command..][0..4], 2);
    put32(out[symtab_command + 4 ..][0..4], 24);
    put32(out[symtab_command + 8 ..][0..4], symbols_offset);
    put32(out[symtab_command + 12 ..][0..4], @intCast(symbols.len));
    put32(out[symtab_command + 16 ..][0..4], @intCast(strings_offset));
    put32(out[symtab_command + 20 ..][0..4], @intCast(strings_len));
    return out[0 .. strings_offset + strings_len];
}

test "Mach-O: external, private-external and common definitions are reported" {
    var buffer: [1024]u8 = undefined;
    const object = buildMacho(&buffer, &.{
        .{ .name = "ltmp0", .kind = 0x0e }, // local, in a section
        .{ .name = "_masked_sum_baseline", .kind = 0x0f }, // N_SECT | N_EXT
        .{ .name = "_memcpy", .kind = 0x01 }, // undefined external
        .{ .name = "_hidden_helper", .kind = 0x1f }, // N_SECT | N_EXT | N_PEXT
        .{ .name = "_common_table", .kind = 0x01, .value = 64 },
        .{ .name = "_absolute", .kind = 0x03 }, // N_ABS | N_EXT
        .{ .name = "debug_entry", .kind = 0x64 | 0x01 }, // stab
    });
    var memory: Memory_Source = .{ .bytes = object };
    var collected: Collected = .{};
    try testing.expectEqual(Format.macho64, try scan(memory.source(), collected.visitor()));
    try collected.expect(&.{ "_masked_sum_baseline", "_hidden_helper", "_common_table", "_absolute" });
    const check = try checkSuffix(memory.source(), "_baseline");
    try testing.expectEqual(@as(u32, 3), check.foreign);
    try testing.expectEqualStrings("_hidden_helper", check.firstForeign());
}

test "a file that is not a supported object is refused, and a cut file is unreadable" {
    var text: Memory_Source = .{ .bytes = "pub const name = \"v3\";\n" };
    try testing.expectError(error.UnknownFormat, checkSuffix(text.source(), "_v3"));
    var big_endian: Memory_Source = .{ .bytes = "\x7fELF\x02\x02\x01\x00" };
    try testing.expectError(error.UnknownFormat, checkSuffix(big_endian.source(), "_v3"));
    var empty: Memory_Source = .{ .bytes = "" };
    try testing.expectError(error.Unreadable, checkSuffix(empty.source(), "_v3"));

    var buffer: [1024]u8 = undefined;
    const object = buildElf(&buffer, &.{
        .{ .name = "", .binding = 0, .section = 0 },
        .{ .name = "masked_sum_v3", .binding = 1, .section = 1 },
    }, 1);
    var cut: Memory_Source = .{ .bytes = object[0 .. object.len - 100] };
    try testing.expectError(error.Unreadable, checkSuffix(cut.source(), "_v3"));
}

test "a name longer than the limit is reported cut and never matches a suffix" {
    var buffer: [2048]u8 = undefined;
    const long_name = "x" ** (MAX_SYMBOL_NAME + 20) ++ "_v3";
    const object = buildElf(&buffer, &.{
        .{ .name = "", .binding = 0, .section = 0 },
        .{ .name = long_name, .binding = 1, .section = 1 },
    }, 1);
    var memory: Memory_Source = .{ .bytes = object };
    const check = try checkSuffix(memory.source(), "_v3");
    try testing.expectEqual(@as(u32, 1), check.foreign);
    try testing.expectEqual(@as(usize, MAX_SYMBOL_NAME), check.firstForeign().len);
}
