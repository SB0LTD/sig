//! Static libraries, written with zpm's archive library (module `sig_archive`) instead of LLVM.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const build_options = @import("build_options");

/// Whether this compiler was built with zpm's archive library.
pub const have = @hasDecl(build_options, "have_archive") and build_options.have_archive;

pub const lib = if (have) @import("sig_archive") else struct {
    pub const Format = enum { gnu, bsd, darwin, coff };
};

pub const Format = lib.Format;

pub fn defaultFormat(target: *const std.Target) Format {
    return switch (target.os.tag) {
        .windows => .coff,
        else => if (target.os.tag.isDarwin()) .darwin else .gnu,
    };
}

pub const Item = struct {
    /// As it stands in the archive. In a thin one the path from the archive's directory.
    name: []const u8,
    date: u64 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    mode: u32 = 0o644,
    data: []const u8,
};

pub const Options = struct {
    format: Format,
    thin: bool = false,
    index: bool = true,
    /// Of an archive that is replaced.
    permissions: Io.File.Permissions = .default_file,
};

/// What went wrong with which member.
pub const Failure = struct {
    member: ?usize = null,
};

/// Reads the symbols of all members, and says where everything goes. `total` of the result is the
/// size of the archive, `write` writes it. `arena` and `items` have to live until then.
pub fn plan(arena: Allocator, items: []const Item, options: Options, failure: *Failure) !lib.Writer {
    comptime std.safety.assert(have);

    var defined: std.ArrayList(lib.Symbol) = .empty;
    const members = try arena.alloc(lib.Input, items.len);
    const any_ec = options.format == .coff and for (items) |item| {
        if (lib.symbols.isArm64Ec(item.data)) break true;
    } else false;
    for (members, items, 0..) |*member, item, i| {
        member.* = .{
            .name = item.name,
            .date = item.date,
            .uid = item.uid,
            .gid = item.gid,
            .mode = item.mode,
            .data = item.data,
        };
        if (!options.index) continue;
        failure.member = i;
        const ec = any_ec and lib.symbols.isForEcIndex(item.data);
        var it: lib.symbols.Iterator = try .init(item.data);
        while (try it.next()) |name| try defined.append(arena, .{ .name = name, .member = @intCast(i), .ec = ec });
    }
    failure.member = null;

    const offsets = try arena.alloc(u64, items.len);
    const order = try arena.alloc(u32, defined.items.len);
    return lib.Writer.init(.{
        .format = options.format,
        .thin = options.thin,
        .index = options.index,
    }, members, defined.items, offsets, order);
}

/// Writes an archive in one step, so that nobody ever sees half of it.
pub fn save(
    arena: Allocator,
    io: Io,
    dir: Io.Dir,
    sub_path: []const u8,
    items: []const Item,
    options: Options,
    failure: *Failure,
) !void {
    const writer = try plan(arena, items, options, failure);
    var atomic = try dir.createFileAtomic(io, sub_path, .{
        .permissions = options.permissions,
        .make_path = true,
        .replace = true,
    });
    defer atomic.deinit(io);
    var buffer: [16 * 1024]u8 = undefined;
    var file_writer = atomic.file.writer(io, &buffer);
    writer.write(&file_writer.interface) catch return file_writer.err.?;
    file_writer.interface.flush() catch return file_writer.err.?;
    try atomic.replace(io);
}

/// `ar rcs` of files, as the compiler does it for `build-lib`.
pub fn saveFiles(
    arena: Allocator,
    io: Io,
    dir: Io.Dir,
    sub_path: []const u8,
    files: []const []const u8,
    format: Format,
    failure: *Failure,
) !void {
    const items = try arena.alloc(Item, files.len);
    for (items, files, 0..) |*item, path, i| {
        failure.member = i;
        item.* = .{
            .name = std.fs.path.basename(path),
            .data = try Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited),
        };
    }
    try save(arena, io, dir, sub_path, items, .{ .format = format }, failure);
}

/// A sentence for the user.
pub fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.InvalidObject => "the object file is damaged",
        error.UnsupportedBitcode => "LLVM bitcode is not supported in archives",
        error.UniversalArchive => "this file has archives for several processors; take one of them out with lipo first",
        error.InvalidArchive => "this is not an archive, or it is damaged",
        error.UnsupportedNestedThin => "a thin archive that refers to members of other archives is not supported",
        error.TooManyMembers => "a COFF archive holds at most 65535 members",
        error.TooLarge => "the archive is too large for its format",
        error.InvalidName => "a member's name is empty or has a line break in it",
        error.ThinUnsupported => "only GNU archives can be thin",
        else => |e| @errorName(e),
    };
}
