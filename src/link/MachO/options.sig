//! Linker options of Apple's `ld` that only the Mach-O linker knows, with their reader for the
//! command line. `sig build-exe` and friends take them directly, `sig cc` behind `-Wl,` and, where
//! clang has them too, without it.

const std = @import("std");
const macho = std.macho;
const mem = std.mem;
const fatal = std.process.fatal;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Path = std.Build.Cache.Path;

pub const Options = struct {
    /// Only these symbols are exported, if there is a list.
    exported: ?SymbolSet = null,
    /// These symbols are not exported.
    unexported: SymbolSet = .{},
    /// Entries of the order file, best first.
    order: std.ArrayList([]const u8) = .empty,
    /// Sections filled from files.
    sections: std.ArrayList(CreatedSection) = .empty,
    aliases: std.ArrayList(Alias) = .empty,
    /// Undefined symbols that are looked up at run time.
    dynamic_lookup: SymbolSet = .{},
    /// A plugin instead of a dynamic library: only for `dlopen`, has no install name.
    bundle: bool = false,
    /// The program that loads the bundle, whose symbols the bundle may use.
    bundle_loader: ?Path = null,
    /// Where to write the list of all sections and symbols.
    map: ?[]const u8 = null,
    /// A cached output has no map: this number is different every time if one is wanted.
    map_nonce: u64 = 0,
    adhoc_codesign: ?bool = null,
    /// Null: by the deployment target.
    fixup_chains: ?bool = null,
    platform_version: ?PlatformVersion = null,

    pub const CreatedSection = struct {
        segname: []const u8,
        sectname: []const u8,
        path: Path,
    };

    pub const Alias = struct {
        target: []const u8,
        name: []const u8,
    };

    /// Versions are encoded as in load commands: 16 bits, 8 bits and 8 bits.
    pub const PlatformVersion = struct {
        /// Null with the options that name the system only through the version.
        platform: ?macho.PLATFORM,
        min: ?u32,
        sdk: ?u32,
    };

    /// What `parse` made of an argument.
    pub const Parsed = union(enum) {
        /// Not one of these options.
        unknown,
        done,
        /// A library or object file to link.
        path: Input,
        /// A library to look for.
        name: Input,

        pub const Input = struct {
            text: []const u8,
            reexport: bool = false,
            hidden: bool = false,
            must_link: bool = false,
        };
    };

    /// Reads the option `arg`; `args` has its parameters: `fn nextOrFatal(*@This()) []const u8`.
    pub fn parse(options: *Options, arena: Allocator, io: Io, arg: []const u8, args: anytype) Allocator.Error!Parsed {
        const Option = enum {
            @"-exported_symbols_list",
            @"-exported_symbol",
            @"-no_exported_symbols",
            @"-unexported_symbols_list",
            @"-unexported_symbol",
            @"-order_file",
            @"-sectcreate",
            @"-alias",
            @"-alias_list",
            @"-U",
            @"-bundle",
            @"-bundle_loader",
            @"-map",
            @"-adhoc_codesign",
            @"-no_adhoc_codesign",
            @"-fixup_chains",
            @"-no_fixup_chains",
            @"-platform_version",
            @"-macos_version_min",
            @"-macosx_version_min",
            @"-sdk_version",
            @"-force_load",
            @"-load_hidden",
            @"-reexport_library",
        };
        const option = std.meta.stringToEnum(Option, arg) orelse {
            if (mem.cutPrefix(u8, arg, "-reexport-l")) |name| {
                if (name.len != 0) return .{ .name = .{ .text = name, .reexport = true } };
            }
            if (mem.cutPrefix(u8, arg, "-hidden-l")) |name| {
                if (name.len != 0) return .{ .name = .{ .text = name, .hidden = true } };
            }
            return .unknown;
        };
        switch (option) {
            .@"-exported_symbols_list" => {
                if (options.exported == null) options.exported = .{};
                try options.exported.?.addFile(arena, io, args.nextOrFatal());
            },
            .@"-exported_symbol" => {
                if (options.exported == null) options.exported = .{};
                try options.exported.?.add(arena, args.nextOrFatal());
            },
            .@"-no_exported_symbols" => if (options.exported == null) {
                options.exported = .{};
            },
            .@"-unexported_symbols_list" => try options.unexported.addFile(arena, io, args.nextOrFatal()),
            .@"-unexported_symbol" => try options.unexported.add(arena, args.nextOrFatal()),
            .@"-order_file" => {
                var lines = try readLines(arena, io, args.nextOrFatal());
                while (lines.next()) |line| try options.order.append(arena, line);
            },
            .@"-sectcreate" => {
                const segname = args.nextOrFatal();
                const sectname = args.nextOrFatal();
                const path = args.nextOrFatal();
                for ([_][]const u8{ segname, sectname }) |name| {
                    if (name.len == 0 or name.len > 16) {
                        fatal("-sectcreate: a segment or section name has 1 to 16 characters: {s}", .{name});
                    }
                }
                if (mem.eql(u8, segname, "__PAGEZERO") or mem.eql(u8, segname, "__LINKEDIT")) {
                    fatal("-sectcreate: no section can be in {s}", .{segname});
                }
                try options.sections.append(arena, .{
                    .segname = segname,
                    .sectname = sectname,
                    .path = .initCwd(path),
                });
            },
            .@"-alias" => {
                const target = args.nextOrFatal();
                try options.aliases.append(arena, .{ .target = target, .name = args.nextOrFatal() });
            },
            .@"-alias_list" => {
                const path = args.nextOrFatal();
                var lines = try readLines(arena, io, path);
                while (lines.next()) |line| {
                    var words = mem.tokenizeAny(u8, line, " \t");
                    const target = words.next() orelse continue;
                    const name = words.next() orelse fatal("{s}: alias without a name: {s}", .{ path, line });
                    try options.aliases.append(arena, .{ .target = target, .name = name });
                }
            },
            .@"-U" => try options.dynamic_lookup.add(arena, args.nextOrFatal()),
            .@"-bundle" => options.bundle = true,
            .@"-bundle_loader" => options.bundle_loader = .initCwd(args.nextOrFatal()),
            .@"-map" => {
                options.map = args.nextOrFatal();
                io.random(@ptrCast(&options.map_nonce));
            },
            .@"-adhoc_codesign" => options.adhoc_codesign = true,
            .@"-no_adhoc_codesign" => options.adhoc_codesign = false,
            .@"-fixup_chains" => options.fixup_chains = true,
            .@"-no_fixup_chains" => options.fixup_chains = false,
            .@"-platform_version" => {
                const platform = args.nextOrFatal();
                const min = args.nextOrFatal();
                const sdk = args.nextOrFatal();
                options.platform_version = .{
                    .platform = platformFromName(platform) orelse
                        fatal("-platform_version: unknown platform {s}", .{platform}),
                    .min = versionOrFatal(arg, min),
                    .sdk = versionOrFatal(arg, sdk),
                };
            },
            .@"-macos_version_min", .@"-macosx_version_min" => {
                const sdk = if (options.platform_version) |version| version.sdk else null;
                options.platform_version = .{
                    .platform = .MACOS,
                    .min = versionOrFatal(arg, args.nextOrFatal()),
                    .sdk = sdk,
                };
            },
            .@"-sdk_version" => {
                const sdk = versionOrFatal(arg, args.nextOrFatal());
                if (options.platform_version) |*version| {
                    version.sdk = sdk;
                } else {
                    options.platform_version = .{ .platform = null, .min = null, .sdk = sdk };
                }
            },
            .@"-force_load" => return .{ .path = .{ .text = args.nextOrFatal(), .must_link = true } },
            .@"-load_hidden" => return .{ .path = .{ .text = args.nextOrFatal(), .hidden = true } },
            .@"-reexport_library" => return .{ .path = .{ .text = args.nextOrFatal(), .reexport = true } },
        }
        return .done;
    }

    /// Whether there is an option that other linkers do not have. The lists of exported symbols are
    /// not counted: the names in them mean something elsewhere too.
    pub fn any(options: *const Options) bool {
        return options.unexported.count() != 0 or
            options.order.items.len != 0 or
            options.sections.items.len != 0 or
            options.aliases.items.len != 0 or
            options.dynamic_lookup.count() != 0 or
            options.bundle or
            options.bundle_loader != null or
            options.map != null or
            options.adhoc_codesign != null or
            options.fixup_chains != null or
            options.platform_version != null;
    }

    /// Whether a symbol that other files may see is exported.
    pub fn exports(options: *const Options, name: []const u8) bool {
        if (options.unexported.contains(name)) return false;
        const exported = if (options.exported) |*set| set else return true;
        return exported.contains(name);
    }

    pub fn restrictsExports(options: *const Options) bool {
        return options.exported != null or options.unexported.count() != 0;
    }

    pub fn hash(options: *const Options, man: *std.Build.Cache.Manifest) Allocator.Error!void {
        man.hash.add(options.exported != null);
        if (options.exported) |*set| set.hash(man);
        options.unexported.hash(man);
        man.hash.addListOfBytes(options.order.items);
        man.hash.add(options.sections.items.len);
        for (options.sections.items) |section| {
            man.hash.addBytes(section.segname);
            man.hash.addBytes(section.sectname);
            _ = try man.addInputPath(section.path, .{});
        }
        man.hash.add(options.aliases.items.len);
        for (options.aliases.items) |alias| {
            man.hash.addBytes(alias.target);
            man.hash.addBytes(alias.name);
        }
        options.dynamic_lookup.hash(man);
        man.hash.add(options.bundle);
        try man.addInputPathOptional(options.bundle_loader, .{});
        man.hash.add(options.map_nonce);
        man.hash.addOptional(options.adhoc_codesign);
        man.hash.addOptional(options.fixup_chains);
        man.hash.add(options.platform_version != null);
        if (options.platform_version) |version| {
            man.hash.add(@as(u32, if (version.platform) |platform| @backingInt(platform) else 0));
            man.hash.addOptional(version.min);
            man.hash.addOptional(version.sdk);
        }
    }
};

/// Names of symbols, some of them patterns with `*`, `?` and `[...]`.
pub const SymbolSet = struct {
    names: std.array_hash_map.String(void) = .empty,
    patterns: std.array_hash_map.String(void) = .empty,

    pub fn add(set: *SymbolSet, arena: Allocator, name: []const u8) Allocator.Error!void {
        const is_pattern = mem.findAny(u8, name, "*?[") != null;
        try (if (is_pattern) &set.patterns else &set.names).put(arena, name, {});
    }

    fn addFile(set: *SymbolSet, arena: Allocator, io: Io, path: []const u8) Allocator.Error!void {
        var lines = try readLines(arena, io, path);
        while (lines.next()) |line| try set.add(arena, line);
    }

    pub fn count(set: *const SymbolSet) usize {
        return set.names.count() + set.patterns.count();
    }

    pub fn contains(set: *const SymbolSet, name: []const u8) bool {
        if (set.names.contains(name)) return true;
        for (set.patterns.keys()) |pattern| if (matches(pattern, name)) return true;
        return false;
    }

    fn hash(set: *const SymbolSet, man: *std.Build.Cache.Manifest) void {
        man.hash.addListOfBytes(set.names.keys());
        man.hash.addListOfBytes(set.patterns.keys());
    }
};

/// Shell patterns: `*` is any text, `?` any character, `[a-z_]` one of a set.
pub fn matches(pattern: []const u8, name: []const u8) bool {
    var p: usize = 0;
    var n: usize = 0;
    // Where to go on after the last star if the rest does not fit.
    var star: ?struct { p: usize, n: usize } = null;
    while (n < name.len) {
        if (p < pattern.len) {
            if (pattern[p] == '*') {
                star = .{ .p = p + 1, .n = n };
                p += 1;
                continue;
            }
            if (matchOne(pattern[p..], name[n])) |len| {
                p += len;
                n += 1;
                continue;
            }
        }
        if (star) |*last| {
            last.n += 1;
            p = last.p;
            n = last.n;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// The length of the first element of `pattern`, which is not a star, if `char` fits it.
fn matchOne(pattern: []const u8, char: u8) ?usize {
    switch (pattern[0]) {
        '?' => return 1,
        '[' => if (mem.findScalar(u8, pattern, ']')) |end| {
            const set = pattern[1..end];
            var i: usize = 0;
            while (i < set.len) {
                if (i + 2 < set.len and set[i + 1] == '-') {
                    if (set[i] <= char and char <= set[i + 2]) return end + 1;
                    i += 3;
                } else {
                    if (set[i] == char) return end + 1;
                    i += 1;
                }
            }
            return null;
        },
        else => {},
    }
    return if (pattern[0] == char) 1 else null;
}

/// The lines of a list, without comments (`#` to the end of the line) and empty lines.
const Lines = struct {
    it: mem.SplitIterator(u8, .scalar),

    fn next(lines: *Lines) ?[]const u8 {
        while (lines.it.next()) |line| {
            const end = mem.findScalar(u8, line, '#') orelse line.len;
            const text = mem.trim(u8, line[0..end], " \t\r");
            if (text.len != 0) return text;
        }
        return null;
    }
};

fn readLines(arena: Allocator, io: Io, path: []const u8) Allocator.Error!Lines {
    const content = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 * 1024 * 1024)) catch |err|
        fatal("unable to read {q}: {t}", .{ path, err });
    return .{ .it = mem.splitScalar(u8, content, '\n') };
}

fn platformFromName(name: []const u8) ?macho.PLATFORM {
    const names = [_]struct { []const u8, macho.PLATFORM }{
        .{ "macos", .MACOS },
        .{ "ios", .IOS },
        .{ "tvos", .TVOS },
        .{ "watchos", .WATCHOS },
        .{ "bridgeos", .BRIDGEOS },
        .{ "mac-catalyst", .MACCATALYST },
        .{ "ios-macabi", .MACCATALYST },
        .{ "ios-simulator", .IOSSIMULATOR },
        .{ "tvos-simulator", .TVOSSIMULATOR },
        .{ "watchos-simulator", .WATCHOSSIMULATOR },
        .{ "driverkit", .DRIVERKIT },
        .{ "visionos", .VISIONOS },
        .{ "xros", .VISIONOS },
        .{ "visionos-simulator", .VISIONOSSIMULATOR },
        .{ "xros-simulator", .VISIONOSSIMULATOR },
    };
    for (names) |entry| if (mem.eql(u8, entry[0], name)) return entry[1];
    const number = std.fmt.parseUnsigned(u32, name, 10) catch return null;
    for (names) |entry| if (@backingInt(entry[1]) == number) return entry[1];
    return null;
}

fn versionOrFatal(option: []const u8, text: []const u8) u32 {
    return parseVersion(text) orelse fatal("{s}: not a version: {s}", .{ option, text });
}

fn parseVersion(text: []const u8) ?u32 {
    var parts = mem.splitScalar(u8, text, '.');
    var version: u32 = 0;
    const limits = [_]u32{ 0xffff, 0xff, 0xff };
    for (limits, 0..) |limit, i| {
        const part = parts.next() orelse {
            if (i == 0) return null;
            version <<= 8;
            continue;
        };
        const number = std.fmt.parseUnsigned(u32, part, 10) catch return null;
        if (number > limit) return null;
        version = if (i == 0) number else (version << 8) | number;
    }
    return if (parts.next() == null) version else null;
}

test matches {
    const expect = std.testing.expect;
    try expect(matches("_foo", "_foo"));
    try expect(!matches("_foo", "_foobar"));
    try expect(matches("_foo*", "_foobar"));
    try expect(matches("_foo*", "_foo"));
    try expect(matches("*bar", "_foobarbar"));
    try expect(matches("_*o?a*r", "_foobar"));
    try expect(!matches("_*x*", "_foobar"));
    try expect(matches("_v[0-9_]", "_v7"));
    try expect(matches("_v[0-9_]", "_v_"));
    try expect(!matches("_v[0-9_]", "_vx"));
    try expect(matches("*", ""));
    try expect(!matches("?", ""));
}

test parseVersion {
    const expectEqual = std.testing.expectEqual;
    try expectEqual(@as(?u32, 0x000d0000), parseVersion("13"));
    try expectEqual(@as(?u32, 0x000e0201), parseVersion("14.2.1"));
    try expectEqual(@as(?u32, null), parseVersion("14.300"));
    try expectEqual(@as(?u32, null), parseVersion("1.2.3.4"));
    try expectEqual(@as(?u32, null), parseVersion(""));
}

test "reading options" {
    const Args = struct {
        args: []const []const u8,
        fn nextOrFatal(it: *@This()) []const u8 {
            defer it.args = it.args[1..];
            return it.args[0];
        }
    };
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;

    var options: Options = .{};
    var args: Args = .{ .args = &.{
        "-exported_symbol",   "_api_*",
        "-unexported_symbol", "_api_private",
        "-alias",             "_old",
        "_new",               "-reexport-lz",
        "-platform_version",  "macos",
        "13.0",               "14.2",
        "-bundle",
    } };
    try std.testing.expect(!options.any());
    while (args.args.len != 0) switch (try options.parse(arena, io, args.nextOrFatal(), &args)) {
        .done => {},
        .name => |input| {
            try std.testing.expectEqualStrings("z", input.text);
            try std.testing.expect(input.reexport);
        },
        .unknown, .path => return error.TestUnexpectedResult,
    };
    try std.testing.expect(options.any());
    try std.testing.expect(options.bundle);
    try std.testing.expect(options.exports("_api_open"));
    try std.testing.expect(!options.exports("_api_private"));
    try std.testing.expect(!options.exports("_other"));
    try std.testing.expectEqualStrings("_old", options.aliases.items[0].target);
    try std.testing.expectEqualStrings("_new", options.aliases.items[0].name);
    try std.testing.expectEqual(@as(?u32, 0x000e0200), options.platform_version.?.sdk);
    try std.testing.expectEqual(Options.Parsed.unknown, try options.parse(arena, io, "-lSystem", &args));
}
