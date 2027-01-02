const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const mem = std.mem;
const path = std.Io.Dir.path;
const assert = std.safety.assert;
const log = std.log.scoped(.mingw);

const builtin = @import("builtin");
const Compilation = @import("../Compilation.sig");
const build_options = @import("build_options");
const Cache = std.Build.Cache;
const dev = @import("../dev.sig");
const def = @import("mingw/def.sig");
const implib = @import("mingw/implib.sig");

const Preprocessor = @import("mingw/Preprocessor.sig");

test {
    _ = def;
    _ = implib;
    _ = Preprocessor;
}

/// Of the files written in Sig, in the library directory.
const sig_dir = "c" ++ path.sep_str ++ "mingw" ++ path.sep_str;

pub const CrtFile = enum {
    crt2_o,
    dllcrt2_o,
    libmingw32_lib,
    /// The identifiers of interfaces, classes and properties.
    guid_lib,
};

/// TODO replace anyerror with explicit error set, recording user-friendly errors with
/// lockAndSetMiscFailure and returning error.AlreadyReported. see libcxx.sig for example.
pub fn buildCrtFile(comp: *Compilation, crt_file: CrtFile, prog_node: std.Progress.Node) anyerror!void {
    switch (crt_file) {
        .crt2_o => return comp.buildCrtFileFromSig(
            if (comp.mingw_unicode_entry_point) sig_dir ++ "crt2w.sig" else sig_dir ++ "crt2.sig",
            "crt2",
            .Obj,
            .@"mingw-w64 crt2.o",
            prog_node,
        ),

        .dllcrt2_o => return comp.buildCrtFileFromSig(
            sig_dir ++ "dllcrt2.sig",
            "dllcrt2",
            .Obj,
            .@"mingw-w64 dllcrt2.o",
            prog_node,
        ),

        .libmingw32_lib => return comp.buildCrtFileFromSig(
            "c.sig",
            "libmingw32",
            .Lib,
            .@"mingw-w64 libmingw32.lib",
            prog_node,
        ),

        // Apart from the rest, so that only a program that uses one of the names loads them.
        .guid_lib => return comp.buildCrtFileFromSig(
            sig_dir ++ "guid.sig",
            "libguid",
            .Lib,
            .@"mingw-w64 libguid.lib",
            prog_node,
        ),
    }
}

pub fn buildImportLib(comp: *Compilation, lib_name: []const u8, prog_node: std.Progress.Node) !Cache.Path {
    dev.check(.build_import_lib);

    log.debug("buildImportLib({s})", .{lib_name});

    const sub_node = prog_node.start(lib_name, 0);
    defer sub_node.end();

    const gpa = comp.gpa;
    const io = comp.io;

    var arena_allocator = std.heap.ArenaAllocator.init(gpa);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    const def_names: []const []const u8 = merged_import_libs.get(lib_name) orelse (&lib_name)[0..1];
    const def_file_paths = try arena.alloc(Cache.Path, def_names.len);
    for (def_file_paths, def_names) |*def_file_path, def_name| {
        def_file_path.* = .{
            .root_dir = comp.dirs.sig_lib,
            .sub_path = findDef(arena, io, comp.getTarget(), comp.dirs.sig_lib, def_name) catch |err| switch (err) {
                error.FileNotFound => return error.DefNotFound,
                else => |e| return e,
            },
        };
    }

    const target = comp.getTarget();

    // Use the global cache directory.
    var cache: Cache = .{
        .gpa = gpa,
        .io = io,
        .manifest_dir = try comp.dirs.global_cache.handle.createDirPathOpen(io, "h", .{}),
        .cwd = comp.dirs.cwd,
    };
    cache.addPrefix(.{ .path = null, .handle = Io.Dir.cwd() });
    cache.addPrefix(comp.dirs.sig_lib);
    cache.addPrefix(comp.dirs.global_cache);
    defer cache.manifest_dir.close(io);

    cache.hash.addBytes(build_options.version);
    cache.hash.addBytes(build_options.sig_version);
    cache.hash.addOptionalBytes(comp.dirs.sig_lib.path);
    cache.hash.add(target.cpu.arch);
    cache.hash.addBytes(lib_name);

    var man = cache.obtain();
    defer man.deinit();

    for (def_file_paths) |def_file_path| {
        _ = try man.addInputPath(def_file_path, .{});
    }

    const final_lib_basename = try gpa.print("{s}.lib", .{lib_name});
    errdefer gpa.free(final_lib_basename);

    var diag: Cache.Manifest.CheckDiagnostic = undefined;
    const status = man.check(&diag, prog_node) catch |err| switch (err) {
        error.CacheCheckFailed => {
            comp.lockAndSetMiscFailure(.windows_import_lib, "{s} cache check failed: {f}", .{
                final_lib_basename, diag.fmt(&man),
            });
            return error.AlreadyReported;
        },
        error.OutOfMemory, error.Canceled => |e| return e,
    };
    log.debug("{s} cache {f}", .{ final_lib_basename, status.fmt(&man) });
    if (status == .hit) {
        const digest = man.hitDigestHex();
        const sub_path = try std.fs.path.join(gpa, &.{ "o", &digest, final_lib_basename });
        errdefer gpa.free(sub_path);

        comp.mutex.lockUncancelable(io);
        defer comp.mutex.unlock(io);
        try comp.crt_files.ensureUnusedCapacity(gpa, 1);

        const crt_file_path: Cache.Path = .{
            .root_dir = comp.dirs.global_cache,
            .sub_path = sub_path,
        };
        comp.crt_files.putAssumeCapacityNoClobber(final_lib_basename, .{
            .full_object_path = crt_file_path,
            .lock = man.toOwnedLock(),
        });
        return crt_file_path;
    }

    const digest = man.missDigestHex();
    const o_sub_path = try std.fs.path.join(arena, &[_][]const u8{ "o", &digest });
    var o_dir = try comp.dirs.global_cache.handle.createDirPathOpen(io, o_sub_path, .{});
    defer o_dir.close(io);

    const sep = path.sep_str;
    const include_dir: Cache.Path = .{
        .root_dir = comp.dirs.sig_lib,
        .sub_path = "libc" ++ sep ++ "mingw" ++ sep ++ "def-include",
    };

    var members: implib.Members = .{ .arena = .init(gpa) };
    defer members.deinit();
    {
        const members_node = sub_node.start("Members", 0);
        defer members_node.end();

        const machine_type = target.toCoffMachine();
        for (def_file_paths) |def_file_path| {
            // Only .def.in files need preprocessing
            const def_needs_preprocessing = mem.endsWith(u8, def_file_path.sub_path, ".def.in");

            const input = switch (def_needs_preprocessing) {
                true => pp: {
                    var aw: Io.Writer.Allocating = .init(gpa);
                    errdefer aw.deinit();

                    var pp_arena = std.heap.ArenaAllocator.init(gpa);
                    defer pp_arena.deinit();
                    var pp: Preprocessor = .{
                        .io = io,
                        .arena = pp_arena.allocator(),
                        .include_dir = include_dir,
                        .target = target,
                    };
                    try pp.preprocess(def_file_path);
                    try pp.prettyPrintTokens(&aw.writer);

                    break :pp try aw.toOwnedSliceSentinel(0);
                },
                false => try def_file_path.root_dir.handle.readFileAllocOptions(io, def_file_path.sub_path, gpa, .unlimited, .of(u8), 0),
            };
            defer gpa.free(input);

            var def_diagnostics: def.Diagnostics = undefined;
            var module_def = def.parse(gpa, input, machine_type, .mingw, &def_diagnostics) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                error.ParseError => {
                    var buffer: [64]u8 = undefined;
                    const stderr = try io.lockStderr(&buffer, null);
                    defer io.unlockStderr();
                    const w = &stderr.file_writer.interface;
                    try w.writeAll("error: ");
                    try def_diagnostics.writeMsg(w, input);
                    try w.writeByte('\n');
                    return error.WritingImportLibFailed;
                },
            };
            defer module_def.deinit();

            module_def.fixupForImportLibraryGeneration(machine_type);

            try implib.appendMembers(&members, gpa, module_def, machine_type);
        }
    }

    const lib_final_path = try std.fs.path.join(gpa, &.{ "o", &digest, final_lib_basename });
    errdefer gpa.free(lib_final_path);

    {
        const lib_final_file = try o_dir.createFile(io, final_lib_basename, .{ .truncate = true });
        defer lib_final_file.close(io);
        var buffer: [1024]u8 = undefined;
        var file_writer = lib_final_file.writer(io, &buffer);
        try implib.writeCoffArchive(gpa, &file_writer.interface, members);
        try file_writer.interface.flush();
    }

    man.finalize() catch |err|
        log.warn("failed to write cache manifest for DLL import {s}.lib: {t}", .{ lib_name, err });

    comp.mutex.lockUncancelable(io);
    defer comp.mutex.unlock(io);
    const crt_file_path: Cache.Path = .{
        .root_dir = comp.dirs.global_cache,
        .sub_path = lib_final_path,
    };
    try comp.crt_files.putNoClobber(gpa, final_lib_basename, .{
        .full_object_path = crt_file_path,
        .lock = man.toOwnedLock(),
    });
    return crt_file_path;
}

pub fn libExists(
    allocator: Allocator,
    io: Io,
    target: *const std.Target,
    SIG_LIB_DIRectory: Cache.Directory,
    lib_name: []const u8,
) !bool {
    const def_names: []const []const u8 = merged_import_libs.get(lib_name) orelse (&lib_name)[0..1];
    for (def_names) |def_name| {
        const s = findDef(allocator, io, target, SIG_LIB_DIRectory, def_name) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => |e| return e,
        };
        allocator.free(s);
    }
    return true;
}

const merged_import_libs = std.StaticStringMap([]const []const u8).initComptime(@as(
    []const struct { []const u8, []const []const u8 },
    @import("mingw/merged_import_libs.zon"),
));

/// This function body is verbose but all it does is test 3 different paths and
/// see if a .def file exists.
fn findDef(
    gpa: Allocator,
    io: Io,
    target: *const std.Target,
    SIG_LIB_DIRectory: Cache.Directory,
    lib_name: []const u8,
) ![]u8 {
    const lib_path = switch (target.cpu.arch) {
        .thumb => "libarm32",
        .aarch64 => "libarm64",
        .x86 => "lib32",
        .x86_64 => "lib64",
        else => unreachable,
    };

    var override_path: std.ArrayList(u8) = .empty;
    defer override_path.deinit(gpa);

    const s = path.sep_str;

    {
        // Try the archtecture-specific path first.
        override_path.shrinkRetainingCapacity(0);
        try override_path.print(gpa, "libc" ++ s ++ "mingw" ++ s ++ "{s}" ++ s ++ "{s}.def", .{ lib_path, lib_name });
        if (SIG_LIB_DIRectory.handle.access(io, override_path.items, .{})) |_| {
            return override_path.toOwnedSlice(gpa);
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        }
    }

    {
        // Try the generic version.
        override_path.shrinkRetainingCapacity(0);
        try override_path.print(gpa, "libc" ++ s ++ "mingw" ++ s ++ "lib-common" ++ s ++ "{s}.def", .{lib_name});
        if (SIG_LIB_DIRectory.handle.access(io, override_path.items, .{})) |_| {
            return override_path.toOwnedSlice(gpa);
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        }
    }

    {
        // Try the generic version and preprocess it.
        override_path.shrinkRetainingCapacity(0);
        try override_path.print(gpa, "libc" ++ s ++ "mingw" ++ s ++ "lib-common" ++ s ++ "{s}.def.in", .{lib_name});
        if (SIG_LIB_DIRectory.handle.access(io, override_path.items, .{})) |_| {
            return override_path.toOwnedSlice(gpa);
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        }
    }

    return error.FileNotFound;
}

pub const always_link_libs = [_][]const u8{
    "api-ms-win-crt-conio-l1-1-0",
    "api-ms-win-crt-convert-l1-1-0",
    "api-ms-win-crt-environment-l1-1-0",
    "api-ms-win-crt-filesystem-l1-1-0",
    "api-ms-win-crt-heap-l1-1-0",
    "api-ms-win-crt-locale-l1-1-0",
    "api-ms-win-crt-math-l1-1-0",
    "api-ms-win-crt-multibyte-l1-1-0",
    "api-ms-win-crt-private-l1-1-0",
    "api-ms-win-crt-process-l1-1-0",
    "api-ms-win-crt-runtime-l1-1-0",
    "api-ms-win-crt-stdio-l1-1-0",
    "api-ms-win-crt-string-l1-1-0",
    "api-ms-win-crt-time-l1-1-0",
    "api-ms-win-crt-utility-l1-1-0",
    "advapi32",
    "kernel32",
    "ntdll",
    "shell32",
    "user32",
};
