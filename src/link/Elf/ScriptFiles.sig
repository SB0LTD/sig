//! Finds the files that a linker script includes: next to the script, else in the working directory.

io: std.Io,
/// The script.
path: Path,
/// What the file with the name `--defsym` has in it.
defsyms: []const u8 = "",
/// The files that were read, allocated like their contents.
opened: std.ArrayList(Path) = .empty,

const ScriptFiles = @This();

pub const max_size: std.Io.Limit = .limited(64 * 1024 * 1024);

pub fn includes(files: *ScriptFiles) Script.Includes {
    return .{ .context = files, .readFn = read };
}

fn read(context: *anyopaque, arena: Allocator, name: []const u8) error{OutOfMemory}!?[]const u8 {
    const files: *ScriptFiles = @ptrCast(@alignCast(context));
    if (files.defsyms.len != 0 and std.mem.eql(u8, name, "--defsym")) return files.defsyms;
    if (!std.fs.path.isAbsolute(name)) if (std.fs.path.dirname(files.path.sub_path)) |directory| {
        const beside: Path = .{
            .root_dir = files.path.root_dir,
            .sub_path = try std.fs.path.join(arena, &.{ directory, name }),
        };
        if (try files.readPath(arena, beside)) |text| return text;
    };
    if (files.path.root_dir.path != null) {
        if (try files.readPath(arena, .{ .root_dir = files.path.root_dir, .sub_path = name })) |text| return text;
    }
    return files.readPath(arena, .initCwd(name));
}

fn readPath(files: *ScriptFiles, arena: Allocator, path: Path) error{OutOfMemory}!?[]const u8 {
    const text = path.root_dir.handle.readFileAlloc(files.io, path.sub_path, arena, max_size) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        // The caller says which file is missing.
        else => return null,
    };
    try files.opened.append(arena, path);
    return text;
}

/// Makes the output depend on the included files. What is wrong with the script is reported when it is
/// applied.
pub fn addInputs(man: *std.Build.Cache.Manifest, gpa: Allocator, io: std.Io, path: Path) error{OutOfMemory}!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = path.root_dir.handle.readFileAlloc(io, path.sub_path, arena, max_size) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return,
    };
    if (std.mem.find(u8, source, "INCLUDE") == null) return;
    var files: ScriptFiles = .{ .io = io, .path = path };
    var failure: Script.Failure = .{};
    _ = Script.parse(arena, source, files.includes(), &failure) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.InvalidScript => {},
    };
    for (files.opened.items) |included| _ = try man.addInputPath(included, .{});
}

const std = @import("std");
const Allocator = std.mem.Allocator;
const Path = std.Build.Cache.Path;
const Script = @import("Script.sig");
