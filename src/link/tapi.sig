const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const log = std.log.scoped(.tapi);
const Allocator = std.mem.Allocator;

const yaml = @import("tapi/yaml.sig");
const Yaml = yaml.Yaml;

const VersionField = union(enum) {
    string: []const u8,
    float: f64,
    int: u64,
};

pub const TbdV3 = struct {
    archs: []const []const u8,
    uuids: []const []const u8,
    platform: []const u8,
    install_name: []const u8,
    current_version: ?VersionField,
    compatibility_version: ?VersionField,
    objc_constraint: ?[]const u8,
    parent_umbrella: ?[]const u8,
    exports: ?[]const struct {
        archs: []const []const u8,
        allowable_clients: ?[]const []const u8,
        re_exports: ?[]const []const u8,
        symbols: ?[]const []const u8,
        weak_symbols: ?[]const []const u8,
        objc_classes: ?[]const []const u8,
        objc_ivars: ?[]const []const u8,
        objc_eh_types: ?[]const []const u8,
    },
};

pub const TbdV4 = struct {
    tbd_version: u3,
    targets: []const []const u8,
    uuids: ?[]const struct {
        target: []const u8,
        value: []const u8,
    },
    install_name: []const u8,
    current_version: ?VersionField,
    compatibility_version: ?VersionField,
    reexported_libraries: ?[]const struct {
        targets: []const []const u8,
        libraries: []const []const u8,
    },
    parent_umbrella: ?[]const struct {
        targets: []const []const u8,
        umbrella: []const u8,
    },
    exports: ?[]const Symbols,
    reexports: ?[]const Symbols,
    allowable_clients: ?[]const struct {
        targets: []const []const u8,
        clients: []const []const u8,
    },
    objc_classes: ?[]const []const u8,
    objc_ivars: ?[]const []const u8,
    objc_eh_types: ?[]const []const u8,

    pub const Symbols = struct {
        targets: []const []const u8,
        symbols: ?[]const []const u8,
        weak_symbols: ?[]const []const u8,
        thread_local_symbols: ?[]const []const u8,
        objc_classes: ?[]const []const u8,
        objc_ivars: ?[]const []const u8,
        objc_eh_types: ?[]const []const u8,
    };
};

/// The newest format is JSON. Whatever has no targets is for all of the library.
const TbdV5 = struct {
    tapi_tbd_version: u32,
    main_library: Library,
    libraries: []const Library = &.{},

    const Targets = ?[]const []const u8;
    const Version = struct { targets: Targets = null, version: []const u8 };

    const Library = struct {
        target_info: []const struct { target: []const u8 },
        install_names: []const struct { targets: Targets = null, name: []const u8 },
        current_versions: []const Version = &.{},
        compatibility_versions: []const Version = &.{},
        reexported_libraries: []const struct { targets: Targets = null, names: []const []const u8 } = &.{},
        exported_symbols: []const Symbols = &.{},
        reexported_symbols: []const Symbols = &.{},
    };

    const Symbols = struct {
        targets: Targets = null,
        data: Names = .{},
        text: Names = .{},
    };

    const Names = struct {
        global: ?[]const []const u8 = null,
        weak: ?[]const []const u8 = null,
        thread_local: ?[]const []const u8 = null,
        objc_class: ?[]const []const u8 = null,
        objc_ivar: ?[]const []const u8 = null,
        objc_eh_type: ?[]const []const u8 = null,
    };

    /// The strings stay where they are.
    fn toV4(arena: Allocator, library: Library) error{ OutOfMemory, NotLibStub }!TbdV4 {
        const targets = try arena.alloc([]const u8, library.target_info.len);
        for (targets, library.target_info) |*target, info| target.* = info.target;
        if (library.install_names.len == 0) return error.NotLibStub;

        const Reexported = @typeInfo(@typeInfo(@FieldType(TbdV4, "reexported_libraries")).optional.child).pointer.child;
        const reexported = try arena.alloc(Reexported, library.reexported_libraries.len);
        for (reexported, library.reexported_libraries) |*out, in| {
            out.* = .{ .targets = in.targets orelse targets, .libraries = in.names };
        }
        return .{
            .tbd_version = 5,
            .targets = targets,
            .uuids = null,
            .install_name = library.install_names[0].name,
            .current_version = if (library.current_versions.len == 0) null else .{ .string = library.current_versions[0].version },
            .compatibility_version = if (library.compatibility_versions.len == 0) null else .{ .string = library.compatibility_versions[0].version },
            .reexported_libraries = reexported,
            .parent_umbrella = null,
            .exports = try convertSymbols(arena, targets, library.exported_symbols),
            .reexports = try convertSymbols(arena, targets, library.reexported_symbols),
            .allowable_clients = null,
            .objc_classes = null,
            .objc_ivars = null,
            .objc_eh_types = null,
        };
    }

    fn convertSymbols(arena: Allocator, targets: []const []const u8, list: []const Symbols) error{OutOfMemory}![]const TbdV4.Symbols {
        const result = try arena.alloc(TbdV4.Symbols, list.len * 2);
        for (list, 0..) |in, i| for ([_]Names{ in.data, in.text }, 0..) |names, j| {
            result[i * 2 + j] = .{
                .targets = in.targets orelse targets,
                .symbols = names.global,
                .weak_symbols = names.weak,
                .thread_local_symbols = names.thread_local,
                .objc_classes = names.objc_class,
                .objc_ivars = names.objc_ivar,
                .objc_eh_types = names.objc_eh_type,
            };
        };
        return result;
    }
};

pub const Tbd = union(enum) {
    v3: TbdV3,
    v4: TbdV4,

    /// Caller owns memory.
    pub fn targets(self: Tbd, gpa: Allocator) error{OutOfMemory}![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        defer out.deinit(gpa);

        switch (self) {
            .v3 => |v3| {
                try out.ensureTotalCapacityPrecise(gpa, v3.archs.len);
                for (v3.archs) |arch| {
                    const target = try gpa.print("{s}-{s}", .{ arch, v3.platform });
                    out.appendAssumeCapacity(target);
                }
            },
            .v4 => |v4| {
                try out.ensureTotalCapacityPrecise(gpa, v4.targets.len);
                for (v4.targets) |t| {
                    out.appendAssumeCapacity(try gpa.dupe(u8, t));
                }
            },
        }

        return out.toOwnedSlice(gpa);
    }

    pub fn currentVersion(self: Tbd) ?VersionField {
        return switch (self) {
            .v3 => |v3| v3.current_version,
            .v4 => |v4| v4.current_version,
        };
    }

    pub fn compatibilityVersion(self: Tbd) ?VersionField {
        return switch (self) {
            .v3 => |v3| v3.compatibility_version,
            .v4 => |v4| v4.compatibility_version,
        };
    }

    pub fn installName(self: Tbd) []const u8 {
        return switch (self) {
            .v3 => |v3| v3.install_name,
            .v4 => |v4| v4.install_name,
        };
    }
};

pub const TapiError = error{
    NotLibStub,
    InputOutput,
} || yaml.YamlError || Io.File.ReadPositionalError;

pub const LibStub = struct {
    /// Underlying memory for stub's contents.
    yaml: Yaml,

    /// Typed contents of the tbd file.
    inner: []Tbd,

    pub fn loadFromFile(allocator: Allocator, io: Io, file: Io.File) TapiError!LibStub {
        const filesize = blk: {
            const stat = file.stat(io) catch break :blk std.math.maxInt(u32);
            break :blk @min(stat.size, std.math.maxInt(u32));
        };
        const source = try allocator.alloc(u8, filesize);
        defer allocator.free(source);
        const amt = try file.readPositionalAll(io, source, 0);
        if (amt != filesize) return error.InputOutput;

        return load(allocator, source);
    }

    pub fn load(allocator: Allocator, source: []const u8) TapiError!LibStub {
        if (mem.startsWith(u8, mem.trimStart(u8, source, " \t\r\n"), "{")) return loadJson(allocator, source);

        var lib_stub = LibStub{
            .yaml = try Yaml.load(allocator, source),
            .inner = undefined,
        };
        errdefer lib_stub.deinit();

        // TODO revisit this logic in the hope of simplifying it.
        lib_stub.inner = blk: {
            err: {
                log.debug("trying to parse as []TbdV4", .{});
                const inner = lib_stub.yaml.parse([]TbdV4) catch break :err;
                var out = try lib_stub.yaml.arena.allocator().alloc(Tbd, inner.len);
                for (inner, 0..) |doc, i| {
                    out[i] = .{ .v4 = doc };
                }
                break :blk out;
            }

            err: {
                log.debug("trying to parse as TbdV4", .{});
                const inner = lib_stub.yaml.parse(TbdV4) catch break :err;
                var out = try lib_stub.yaml.arena.allocator().alloc(Tbd, 1);
                out[0] = .{ .v4 = inner };
                break :blk out;
            }

            err: {
                log.debug("trying to parse as []TbdV3", .{});
                const inner = lib_stub.yaml.parse([]TbdV3) catch break :err;
                var out = try lib_stub.yaml.arena.allocator().alloc(Tbd, inner.len);
                for (inner, 0..) |doc, i| {
                    out[i] = .{ .v3 = doc };
                }
                break :blk out;
            }

            err: {
                log.debug("trying to parse as TbdV3", .{});
                const inner = lib_stub.yaml.parse(TbdV3) catch break :err;
                var out = try lib_stub.yaml.arena.allocator().alloc(Tbd, 1);
                out[0] = .{ .v3 = inner };
                break :blk out;
            }

            return error.NotLibStub;
        };

        return lib_stub;
    }

    fn loadJson(allocator: Allocator, source: []const u8) TapiError!LibStub {
        var arena_allocator: std.heap.ArenaAllocator = .init(allocator);
        errdefer arena_allocator.deinit();
        const arena = arena_allocator.allocator();

        const stub = std.json.parseFromSliceLeaky(TbdV5, arena, source, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => |e| {
                log.debug("invalid JSON: {t}", .{e});
                return error.NotLibStub;
            },
        };
        if (stub.tapi_tbd_version != 5) return error.NotLibStub;

        const inner = try arena.alloc(Tbd, 1 + stub.libraries.len);
        inner[0] = .{ .v4 = try TbdV5.toV4(arena, stub.main_library) };
        for (inner[1..], stub.libraries) |*out, library| out.* = .{ .v4 = try TbdV5.toV4(arena, library) };
        return .{ .yaml = .{ .arena = arena_allocator, .docs = .empty }, .inner = inner };
    }

    pub fn deinit(self: *LibStub) void {
        self.yaml.deinit();
    }
};

test "stub in JSON" {
    const expectEqualStrings = std.testing.expectEqualStrings;
    var stub = try LibStub.load(std.testing.allocator,
        \\{
        \\  "main_library": {
        \\    "compatibility_versions": [{ "version": "1.2" }],
        \\    "current_versions": [{ "version": "3.40" }],
        \\    "exported_symbols": [
        \\      { "data": { "global": ["_var"], "objc_class": ["Thing"], "thread_local": ["_tls"] },
        \\        "text": { "global": ["_func"], "weak": ["_weak"] } },
        \\      { "targets": ["x86_64-macos"], "text": { "global": ["_old"] } }
        \\    ],
        \\    "flags": [{ "attributes": ["not_app_extension_safe"] }],
        \\    "install_names": [{ "name": "/usr/lib/libthing.dylib" }],
        \\    "reexported_libraries": [{ "names": ["/usr/lib/libpart.dylib"] }],
        \\    "target_info": [
        \\      { "min_deployment": "13", "target": "x86_64-macos" },
        \\      { "min_deployment": "13", "target": "arm64-macos" }
        \\    ]
        \\  },
        \\  "libraries": [
        \\    { "install_names": [{ "name": "/usr/lib/libpart.dylib" }], "target_info": [{ "target": "arm64-macos" }] }
        \\  ],
        \\  "tapi_tbd_version": 5
        \\}
    );
    defer stub.deinit();
    try std.testing.expectEqual(2, stub.inner.len);
    const main = stub.inner[0].v4;
    try expectEqualStrings("/usr/lib/libthing.dylib", main.install_name);
    try expectEqualStrings("3.40", main.current_version.?.string);
    try std.testing.expectEqual(2, main.targets.len);
    const exports = main.exports.?;
    try std.testing.expectEqual(4, exports.len);
    try expectEqualStrings("_var", exports[0].symbols.?[0]);
    try expectEqualStrings("_tls", exports[0].thread_local_symbols.?[0]);
    try expectEqualStrings("Thing", exports[0].objc_classes.?[0]);
    try expectEqualStrings("_weak", exports[1].weak_symbols.?[0]);
    try std.testing.expectEqual(2, exports[1].targets.len);
    try std.testing.expectEqual(1, exports[3].targets.len);
    try expectEqualStrings("/usr/lib/libpart.dylib", main.reexported_libraries.?[0].libraries[0]);
    try expectEqualStrings("/usr/lib/libpart.dylib", stub.inner[1].v4.install_name);

    try std.testing.expectError(error.NotLibStub, LibStub.load(std.testing.allocator, "{ \"tapi_tbd_version\": 5 }"));
}

test "thread-local symbols and versions of a stub in YAML" {
    var stub = try LibStub.load(std.testing.allocator,
        \\--- !tapi-tbd
        \\tbd-version:     4
        \\targets:         [ arm64-macos ]
        \\install-name:    '/usr/lib/libthing.dylib'
        \\current-version: 1.40
        \\exports:
        \\  - targets:         [ arm64-macos ]
        \\    symbols:         [ _func ]
        \\    thread-local-symbols: [ _tls ]
        \\...
    );
    defer stub.deinit();
    const main = stub.inner[0].v4;
    try std.testing.expectEqualStrings("1.40", main.current_version.?.string);
    try std.testing.expectEqualStrings("_tls", main.exports.?[0].thread_local_symbols.?[0]);
}
