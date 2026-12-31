//! The options that object files carry for the linker, in their `.drectve` section.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Splits the text at white space. Quotes keep white space and are removed.
pub const Tokenizer = struct {
    text: []const u8,
    pos: usize = 0,

    pub fn init(text: []const u8) Tokenizer {
        const bom = "\xef\xbb\xbf";
        return .{ .text = if (std.mem.startsWith(u8, text, bom)) text[bom.len..] else text };
    }

    fn isSpace(byte: u8) bool {
        return switch (byte) {
            0, ' ', '\t', '\r', '\n' => true,
            else => false,
        };
    }

    pub fn next(t: *Tokenizer, arena: Allocator) Allocator.Error!?[]const u8 {
        while (t.pos < t.text.len and isSpace(t.text[t.pos])) t.pos += 1;
        if (t.pos == t.text.len) return null;
        const start = t.pos;
        var quoted = false;
        var has_quotes = false;
        while (t.pos < t.text.len) : (t.pos += 1) {
            const byte = t.text[t.pos];
            if (byte == '"') {
                quoted = !quoted;
                has_quotes = true;
            } else if (!quoted and isSpace(byte)) break;
        }
        const raw = t.text[start..t.pos];
        if (!has_quotes) return raw;
        const out = try arena.alloc(u8, raw.len);
        var len: usize = 0;
        for (raw) |byte| {
            if (byte == '"') continue;
            out[len] = byte;
            len += 1;
        }
        return out[0..len];
    }
};

pub const Kind = enum {
    aligncomm,
    alternatename,
    base,
    defaultlib,
    delayload,
    entry,
    exclude_symbols,
    @"export",
    failifmismatch,
    heap,
    include,
    manifestdependency,
    manifestuac,
    merge,
    nodefaultlib,
    section,
    stack,
    subsystem,
    /// Known and without a meaning for this linker.
    ignored,
};

pub const Directive = struct {
    kind: Kind,
    value: []const u8,
};

const names = [_]struct { []const u8, Kind }{
    .{ "aligncomm", .aligncomm },
    .{ "alternatename", .alternatename },
    .{ "arm64xsameaddress", .ignored },
    .{ "base", .base },
    .{ "defaultlib", .defaultlib },
    .{ "delayload", .delayload },
    .{ "disallowlib", .nodefaultlib },
    .{ "editandcontinue", .ignored },
    .{ "entry", .entry },
    .{ "exclude-symbols", .exclude_symbols },
    .{ "export", .@"export" },
    .{ "failifmismatch", .failifmismatch },
    .{ "guardsym", .ignored },
    .{ "heap", .heap },
    .{ "include", .include },
    .{ "inferasanlibs", .ignored },
    .{ "manifestdependency", .manifestdependency },
    .{ "manifestuac", .manifestuac },
    .{ "merge", .merge },
    .{ "nodefaultlib", .nodefaultlib },
    .{ "release", .ignored },
    .{ "section", .section },
    .{ "sourcelink", .ignored },
    .{ "stack", .stack },
    .{ "subsystem", .subsystem },
    .{ "throwingnew", .ignored },
};

/// Null when `token` is not an option this linker knows.
pub fn parse(token: []const u8) ?Directive {
    if (token.len < 2) return null;
    if (token[0] != '/' and token[0] != '-') return null;
    const name, const value = std.mem.cutScalar(u8, token[1..], ':') orelse .{ token[1..], "" };
    for (names) |entry| {
        if (std.ascii.eqlIgnoreCase(name, entry[0])) return .{ .kind = entry[1], .value = value };
    }
    return null;
}

/// `name[=internal][,@ordinal[,NONAME]][,DATA][,PRIVATE][,EXPORTAS,name]`
pub const Export = struct {
    /// The name that importers use.
    name: []const u8,
    /// The symbol that it stands for. Same as `name` unless it was given.
    symbol: []const u8,
    /// `dll.function` when another library provides it.
    forward: ?[]const u8 = null,
    /// 0: the linker chooses.
    ordinal: u16 = 0,
    no_name: bool = false,
    data: bool = false,
    constant: bool = false,
    /// Not in the import library.
    private: bool = false,
    /// What programs that use the import library ask the library for, if it is another name.
    import_name: ?[]const u8 = null,

    pub fn parse(text: []const u8) error{InvalidExport}!Export {
        var parts = std.mem.splitScalar(u8, text, ',');
        const first = parts.next().?;
        const name, const target = std.mem.cutScalar(u8, first, '=') orelse .{ first, first };
        if (name.len == 0 or target.len == 0) return error.InvalidExport;
        var result: Export = .{ .name = name, .symbol = target };
        if (isForward(name, target)) result.forward = target;
        while (parts.next()) |part| {
            if (part.len == 0) return error.InvalidExport;
            if (part[0] == '@') {
                result.ordinal = std.fmt.parseUnsigned(u16, part[1..], 10) catch return error.InvalidExport;
                if (result.ordinal == 0) return error.InvalidExport;
            } else if (std.ascii.eqlIgnoreCase(part, "noname")) {
                if (result.ordinal == 0) return error.InvalidExport;
                result.no_name = true;
            } else if (std.ascii.eqlIgnoreCase(part, "data")) {
                result.data = true;
            } else if (std.ascii.eqlIgnoreCase(part, "constant")) {
                result.constant = true;
            } else if (std.ascii.eqlIgnoreCase(part, "private")) {
                result.private = true;
            } else if (std.ascii.eqlIgnoreCase(part, "exportas")) {
                result.name = parts.next() orelse return error.InvalidExport;
                if (result.name.len == 0) return error.InvalidExport;
            } else return error.InvalidExport;
        }
        return result;
    }

    /// `name=dll.function` forwards. Symbols of C++ and names with a leading dot have dots too.
    pub fn isForward(name: []const u8, target: []const u8) bool {
        if (name.ptr == target.ptr or target[0] == '?' or target[0] == '.') return false;
        return std.mem.findScalar(u8, target, '.') != null;
    }
};

/// `reserve[,commit]`, in decimal, hexadecimal with 0x, or octal with 0o.
pub fn parseSizes(text: []const u8) error{InvalidNumber}!struct { u64, ?u64 } {
    const reserve, const commit = std.mem.cutScalar(u8, text, ',') orelse .{ text, "" };
    const first = std.fmt.parseUnsigned(u64, reserve, 0) catch return error.InvalidNumber;
    if (commit.len == 0) return .{ first, null };
    return .{ first, std.fmt.parseUnsigned(u64, commit, 0) catch return error.InvalidNumber };
}

/// The attributes of a section by the letters that `/SECTION` has for them.
pub fn parseSectionFlags(letters: []const u8) error{InvalidFlags}!u32 {
    if (letters.len == 0) return error.InvalidFlags;
    var flags: u32 = 0;
    for (letters) |letter| flags |= switch (std.ascii.toLower(letter)) {
        'd' => 0x0200_0000,
        'k' => 0x0400_0000,
        'p' => 0x0800_0000,
        's' => 0x1000_0000,
        'e' => 0x2000_0000,
        'r' => 0x4000_0000,
        'w' => 0x8000_0000,
        else => return error.InvalidFlags,
    };
    return flags;
}

pub const Subsystem = struct {
    value: u16,
    major: ?u16 = null,
    minor: ?u16 = null,

    /// `name[,major[.minor]]`
    pub fn parse(text: []const u8) error{InvalidSubsystem}!Subsystem {
        const name, const version = std.mem.cutScalar(u8, text, ',') orelse .{ text, "" };
        const values = [_]struct { []const u8, u16 }{
            .{ "native", 1 },                   .{ "windows", 2 },
            .{ "console", 3 },                  .{ "posix", 7 },
            .{ "efi_application", 10 },         .{ "efi_boot_service_driver", 11 },
            .{ "efi_runtime_driver", 12 },      .{ "efi_rom", 13 },
            .{ "boot_application", 16 },
        };
        var result: Subsystem = for (values) |entry| {
            if (std.ascii.eqlIgnoreCase(name, entry[0])) break .{ .value = entry[1] };
        } else return error.InvalidSubsystem;
        if (version.len > 0) {
            const major, const minor = std.mem.cutScalar(u8, version, '.') orelse .{ version, "0" };
            result.major = std.fmt.parseUnsigned(u16, major, 10) catch return error.InvalidSubsystem;
            result.minor = std.fmt.parseUnsigned(u16, minor, 10) catch return error.InvalidSubsystem;
        }
        return result;
    }
};

const testing = std.testing;

test "directives: tokens and quotes" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    var t: Tokenizer = .init("\xef\xbb\xbf   /DEFAULTLIB:\"my lib\" -export:\"a\",data \x00/Include:_x\n");
    const lib = parse((try t.next(arena)).?).?;
    try testing.expectEqual(Kind.defaultlib, lib.kind);
    try testing.expectEqualStrings("my lib", lib.value);
    const exported = parse((try t.next(arena)).?).?;
    try testing.expectEqual(Kind.@"export", exported.kind);
    try testing.expectEqualStrings("a,data", exported.value);
    try testing.expectEqual(Kind.include, parse((try t.next(arena)).?).?.kind);
    try testing.expectEqual(null, try t.next(arena));
    try testing.expectEqual(null, parse("/unheard-of:1"));
    try testing.expectEqual(null, parse("file.obj"));
}

test "directives: exports" {
    const plain: Export = try .parse("f");
    try testing.expectEqualStrings("f", plain.symbol);
    try testing.expectEqual(null, plain.forward);
    const full: Export = try .parse("f=g,@7,NONAME,DATA,PRIVATE");
    try testing.expectEqualStrings("g", full.symbol);
    try testing.expectEqual(@as(u16, 7), full.ordinal);
    try testing.expect(full.no_name and full.data and full.private);
    const forward: Export = try .parse("f=KERNEL32.Sleep");
    try testing.expectEqualStrings("KERNEL32.Sleep", forward.forward.?);
    const cpp: Export = try .parse("f=?a@@YAXXZ");
    try testing.expectEqual(null, cpp.forward);
    try testing.expectError(error.InvalidExport, Export.parse("f,NONAME"));
    try testing.expectError(error.InvalidExport, Export.parse("f,@0"));
    try testing.expectError(error.InvalidExport, Export.parse("f,what"));
}

test "directives: numbers and subsystems" {
    const reserve, const commit = try parseSizes("0x100000,4096");
    try testing.expectEqual(@as(u64, 0x100000), reserve);
    try testing.expectEqual(@as(?u64, 4096), commit);
    const console: Subsystem = try .parse("console,6.02");
    try testing.expectEqual(@as(u16, 3), console.value);
    try testing.expectEqual(@as(?u16, 2), console.minor);
    try testing.expectError(error.InvalidSubsystem, Subsystem.parse("toaster"));
}
